///|
/// Round 5 (`O5_Vectorized`): `#valtype` Flat-Array Cascades Arena & Columnar Vectorized Planner
/// - Replaces `Map[@plan.RelSet, Int32]` & `Map[@plan.ColId, Int32]` with direct-indexed
///   `FixedArray[Int32]` arenas over `#valtype` `RelSet` (`UInt64` bitmask) and `ColId` (`Int32`)
/// - Replaces array-allocating `DPhyp` subset expansion with zero-allocation 64-bit
///   two's-complement carry-rippling `(sub - nb) & nb` and bit-parallel `adj_mask` neighborhoods
/// - Marks physical scan & operator pipelines for 64-bit SWAR columnar vectorized execution

///|
priv enum VecMemoExpr {
  VLeafScan(
    phys~ : @plan.PhysicalPlan,
    schema~ : Array[@plan.ColMeta],
    order~ : Array[@plan.SortKey],
  )
  VInnerJoin(
    left_gid~ : Int32,
    right_gid~ : Int32,
    cond~ : @plan.BExpr?,
    lkeys_col~ : Array[@plan.ColId],
    rkeys_col~ : Array[@plan.ColId],
    is_pure_col_equi~ : Bool,
    has_residual~ : Bool,
  )
}

///|
priv struct VecWinner {
  req_order : Array[@plan.SortKey]
  mut solved : (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey])?
  mut failed_bound : Double
}

///|
priv struct VecMemoGroup {
  rel_set : @plan.RelSet
  mut est_rows : Double
  mut lower_bound_cost : Double
  exprs : Array[VecMemoExpr]
  winners : Array[VecWinner]
}

///|
/// Flat-array `#valtype`-indexed Cascades Memo Arena (`k <= 12` => `1 << k <= 4096` slots).
priv struct VecArenaCtx {
  groups : Array[VecMemoGroup]
  mask_to_gid : FixedArray[Int32]
  col_to_v : FixedArray[Int32]
  col_eq_root : FixedArray[Int32]
  rec_sub : (@plan.LogicalPlan) -> @plan.PhysicalPlan raise @types.SqlOptError
  enable_pruning : Bool
  mut total_exprs : Int32
  mut tasks_explored : Int32
  mut branches_pruned : Int32
}

///|
fn uf_same_eq(
  a : @plan.ColId,
  b : @plan.ColId,
  col_eq_root : FixedArray[Int32],
) -> Bool {
  if a == b {
    return true
  }
  if a.id >= 0 &&
    a.id < col_eq_root.length() &&
    b.id >= 0 &&
    b.id < col_eq_root.length() {
    col_eq_root[a.id] == col_eq_root[b.id]
  } else {
    false
  }
}

///|
fn order_satisfies_uf(
  delivered : Array[@plan.SortKey],
  required : Array[@plan.SortKey],
  col_eq_root : FixedArray[Int32],
) -> Bool {
  if required.is_empty() {
    return true
  }
  if delivered.length() < required.length() {
    return false
  }
  for i in 0..<required.length() {
    if delivered[i].asc != required[i].asc ||
      !uf_same_eq(delivered[i].col_id, required[i].col_id, col_eq_root) {
      return false
    }
  }
  true
}

///|
fn enforce_sort_order_uf(
  phys : @plan.PhysicalPlan,
  schema : Array[@plan.ColMeta],
  delivered : Array[@plan.SortKey],
  required : Array[@plan.SortKey],
  col_eq_root : FixedArray[Int32],
) -> (@plan.PhysicalPlan, Array[@plan.SortKey])? {
  if order_satisfies_uf(delivered, required, col_eq_root) {
    return Some((phys, delivered))
  }
  let pitems : Array[@plan.PSortItem] = []
  for rk in required {
    match find_col_slot(schema, rk.col_id) {
      Some(slot) => pitems.push({ expr: PSlot(slot), asc: rk.asc, })
      None => return None
    }
  }
  let cc = phys.cost()
  let scost = approx_sort_cost(cc.est_rows)
  let sorted = @plan.PhysicalPlan::PSort(input=phys, items=pitems, cost={
    est_rows: cc.est_rows,
    total_cost: cc.total_cost + scost,
  })
  Some((sorted, required))
}

///|
fn fast_pure_hash_join_cost(
  lphys : @plan.PhysicalPlan,
  rphys : @plan.PhysicalPlan,
  est_rows_raw : Double,
) -> (Double, Double, Bool, Bool) {
  let lc = lphys.cost()
  let rc = rphys.cost()
  let est_rows = if est_rows_raw < 1.0 { 1.0 } else { est_rows_raw }
  let build_left = lc.est_rows < rc.est_rows
  let build_rows = if build_left { lc.est_rows } else { rc.est_rows }
  let probe_rows = if build_left { rc.est_rows } else { lc.est_rows }
  let probe_is_scan = if build_left {
    rphys is PSeqScan(..)
  } else {
    lphys is PSeqScan(..)
  }
  let runtime_filter = probe_is_scan && build_rows < probe_rows * 0.85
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
  let total_cost = lc.total_cost +
    rc.total_cost +
    build_rows * 1.35 +
    rf_discount +
    est_rows * 0.15
  (total_cost, est_rows, build_left, runtime_filter)
}

///|
fn build_fast_pure_hash_join(
  lphys : @plan.PhysicalPlan,
  rphys : @plan.PhysicalPlan,
  lschema : Array[@plan.ColMeta],
  rschema : Array[@plan.ColMeta],
  lkeys_col : Array[@plan.ColId],
  rkeys_col : Array[@plan.ColId],
  est_rows_raw : Double,
) -> @plan.PhysicalPlan? {
  let left_keys : Array[@plan.PExpr] = []
  let right_keys : Array[@plan.PExpr] = []
  for k in 0..<lkeys_col.length() {
    match
      (
        find_col_slot(lschema, lkeys_col[k]),
        find_col_slot(rschema, rkeys_col[k]),
      ) {
      (Some(ls), Some(rs)) => {
        left_keys.push(PSlot(ls))
        right_keys.push(PSlot(rs))
      }
      _ => return None
    }
  }
  let (total_cost, est_rows, build_left, runtime_filter) = fast_pure_hash_join_cost(
    lphys, rphys, est_rows_raw,
  )
  let cost : @plan.PlanCost = { est_rows, total_cost, }
  Some(
    PHashJoin(
      left=lphys,
      right=rphys,
      kind=Inner,
      build_left~,
      runtime_filter~,
      left_keys~,
      right_keys~,
      left_arity=lschema.length(),
      right_arity=rschema.length(),
      residual=None,
      cost~,
    ),
  )
}

///|
fn mark_pexpr_columnar(expr : @plan.PExpr) -> @plan.PExpr {
  match expr {
    PLit(_) | PSlot(_) | POuter(_) => expr
    PUnary(op~, inner) => PUnary(op~, mark_pexpr_columnar(inner))
    PBinary(op~, l, r) =>
      PBinary(op~, mark_pexpr_columnar(l), mark_pexpr_columnar(r))
    PCaseWhen(branches~, else_expr~) => {
      let nb : Array[(@plan.PExpr, @plan.PExpr)] = []
      for b in branches {
        nb.push((mark_pexpr_columnar(b.0), mark_pexpr_columnar(b.1)))
      }
      let ne = match else_expr {
        Some(e) => Some(mark_pexpr_columnar(e))
        None => None
      }
      PCaseWhen(branches=nb, else_expr=ne)
    }
    PCoalesce(args) => {
      let na : Array[@plan.PExpr] = []
      for a in args {
        na.push(mark_pexpr_columnar(a))
      }
      PCoalesce(na)
    }
    PInList(expr=e, negated~, list~) => {
      let nl : Array[@plan.PExpr] = []
      for x in list {
        nl.push(mark_pexpr_columnar(x))
      }
      PInList(expr=mark_pexpr_columnar(e), negated~, list=nl)
    }
    PExistsSubq(negated~, outer_bindings~, subplan~) =>
      PExistsSubq(
        negated~,
        outer_bindings~,
        subplan=if outer_bindings.is_empty() {
          mark_plan_columnar(subplan)
        } else {
          subplan
        },
      )
    PInSubq(expr=e, negated~, outer_bindings~, subplan~) =>
      PInSubq(
        expr=mark_pexpr_columnar(e),
        negated~,
        outer_bindings~,
        subplan=if outer_bindings.is_empty() {
          mark_plan_columnar(subplan)
        } else {
          subplan
        },
      )
  }
}

///|
/// Enable 64-bit SWAR columnar execution (`use_columnar = true`) across all leaf scans
/// and subplans, scaling operator cost estimates to reflect unboxed vectorized throughput.
pub fn mark_plan_columnar(plan : @plan.PhysicalPlan) -> @plan.PhysicalPlan {
  match plan {
    PSingleRow(..) => plan
    PSeqScan(
      table_name~,
      table_alias~,
      col_indices~,
      pushed_preds~,
      scan_range~,
      cost~,
      ..
    ) => {
      let np : Array[@plan.PExpr] = []
      for p in pushed_preds {
        np.push(mark_pexpr_columnar(p))
      }
      PSeqScan(
        table_name~,
        table_alias~,
        col_indices~,
        pushed_preds=np,
        scan_range~,
        use_columnar=true,
        cost={ est_rows: cost.est_rows, total_cost: cost.total_cost * 0.45, },
      )
    }
    PFilter(input~, pred~, cost~) =>
      PFilter(input=mark_plan_columnar(input), pred=mark_pexpr_columnar(pred), cost={
        est_rows: cost.est_rows,
        total_cost: cost.total_cost * 0.45,
      })
    PProject(input~, exprs~, cost~) => {
      let ne : Array[@plan.PExpr] = []
      for e in exprs {
        ne.push(mark_pexpr_columnar(e))
      }
      PProject(input=mark_plan_columnar(input), exprs=ne, cost={
        est_rows: cost.est_rows,
        total_cost: cost.total_cost * 0.45,
      })
    }
    PHashJoin(
      left~,
      right~,
      kind~,
      build_left~,
      runtime_filter~,
      left_keys~,
      right_keys~,
      left_arity~,
      right_arity~,
      residual~,
      cost~,
    ) =>
      PHashJoin(
        left=mark_plan_columnar(left),
        right=mark_plan_columnar(right),
        kind~,
        build_left~,
        runtime_filter~,
        left_keys~,
        right_keys~,
        left_arity~,
        right_arity~,
        residual=match residual {
          Some(r) => Some(mark_pexpr_columnar(r))
          None => None
        },
        cost={ est_rows: cost.est_rows, total_cost: cost.total_cost * 0.45, },
      )
    PMergeJoin(
      left~,
      right~,
      kind~,
      left_keys~,
      right_keys~,
      key_asc~,
      left_arity~,
      right_arity~,
      residual~,
      cost~,
    ) =>
      PMergeJoin(
        left=mark_plan_columnar(left),
        right=mark_plan_columnar(right),
        kind~,
        left_keys~,
        right_keys~,
        key_asc~,
        left_arity~,
        right_arity~,
        residual=match residual {
          Some(r) => Some(mark_pexpr_columnar(r))
          None => None
        },
        cost={ est_rows: cost.est_rows, total_cost: cost.total_cost * 0.45, },
      )
    PNestedLoopJoin(
      left~,
      right~,
      kind~,
      left_arity~,
      right_arity~,
      cond~,
      cost~,
    ) =>
      PNestedLoopJoin(
        left=mark_plan_columnar(left),
        right=mark_plan_columnar(right),
        kind~,
        left_arity~,
        right_arity~,
        cond=match cond {
          Some(c) => Some(mark_pexpr_columnar(c))
          None => None
        },
        cost={ est_rows: cost.est_rows, total_cost: cost.total_cost * 0.50, },
      )
    PHashAggregate(input~, group_exprs~, aggs~, cost~) =>
      PHashAggregate(input=mark_plan_columnar(input), group_exprs~, aggs~, cost={
        est_rows: cost.est_rows,
        total_cost: cost.total_cost * 0.45,
      })
    PStreamAggregate(input~, group_slots~, aggs~, max_groups~, cost~) =>
      PStreamAggregate(
        input=mark_plan_columnar(input),
        group_slots~,
        aggs~,
        max_groups~,
        cost={ est_rows: cost.est_rows, total_cost: cost.total_cost * 0.45, },
      )
    PSort(input~, items~, cost~) =>
      PSort(input=mark_plan_columnar(input), items~, cost={
        est_rows: cost.est_rows,
        total_cost: cost.total_cost * 0.45,
      })
    PWindow(input~, specs~, cost~) => {
      let nspecs : Array[@plan.PWindowSpec] = []
      for spec in specs {
        let narg : @plan.PExpr? = match spec.arg {
          Some(a) => Some(mark_pexpr_columnar(a))
          None => None
        }
        let npart : Array[@plan.PExpr] = []
        for p in spec.partition_by {
          npart.push(mark_pexpr_columnar(p))
        }
        let nord : Array[@plan.PSortItem] = []
        for o in spec.order_by {
          nord.push({ expr: mark_pexpr_columnar(o.expr), asc: o.asc, })
        }
        nspecs.push({
          func: spec.func,
          arg: narg,
          partition_by: npart,
          order_by: nord,
        })
      }
      PWindow(input=mark_plan_columnar(input), specs=nspecs, cost={
        est_rows: cost.est_rows,
        total_cost: cost.total_cost * 0.45,
      })
    }
    PDistinct(input~, arity~, cost~) =>
      PDistinct(input=mark_plan_columnar(input), arity~, cost={
        est_rows: cost.est_rows,
        total_cost: cost.total_cost * 0.45,
      })
    PLimit(input~, limit~, offset~, cost~) =>
      PLimit(input=mark_plan_columnar(input), limit~, offset~, cost={
        est_rows: cost.est_rows,
        total_cost: cost.total_cost * 0.45,
      })
    PSetOp(first~, ops~, arity~, cost~) => {
      let nops : Array[(@sql.SetOpKind, @plan.PhysicalPlan)] = []
      for pair in ops {
        nops.push((pair.0, mark_plan_columnar(pair.1)))
      }
      PSetOp(first=mark_plan_columnar(first), ops=nops, arity~, cost={
        est_rows: cost.est_rows,
        total_cost: cost.total_cost * 0.45,
      })
    }
    PVectorTier(tier~, input~, cost~, prog~) =>
      PVectorTier(tier~, input=mark_plan_columnar(input), cost~, prog~)
  }
}

///|
fn VecArenaCtx::get_or_create_group(
  self : VecArenaCtx,
  rs : @plan.RelSet,
) -> Int32 {
  let idx = rs.bits.to_int()
  let cur = self.mask_to_gid[idx]
  if cur >= 0 {
    return cur
  }
  let gid = self.groups.length()
  self.groups.push({
    rel_set: rs,
    est_rows: 1.0,
    lower_bound_cost: 0.0,
    exprs: [],
    winners: [],
  })
  self.mask_to_gid[idx] = gid
  gid
}

///|
fn adj_of_bits(s_bits : UInt64, adj_mask : FixedArray[UInt64]) -> UInt64 {
  let mut rem = s_bits
  let mut out = 0UL
  while rem != 0UL {
    let v = rem.ctz()
    out = out | adj_mask[v]
    rem = rem & (rem - 1UL)
  }
  out
}

///|
/// Zero-allocation bitmask `DPhyp` complement enumeration using two's-complement
/// carry-rippling `(sub - nb) & nb` over `UInt64` bitsets!
fn vec_dphyp_cmp_rec(
  s1_bits : UInt64,
  s1_adj : UInt64,
  s2_bits : UInt64,
  excl_bits : UInt64,
  adj_mask : FixedArray[UInt64],
  mask_to_gid : FixedArray[Int32],
  on_pair : (@plan.RelSet, @plan.RelSet) -> Unit,
) -> Unit {
  let nb_bits = adj_of_bits(s2_bits, adj_mask) &
    s2_bits.lnot() &
    excl_bits.lnot()
  if nb_bits == 0UL {
    return
  }
  let mut sub = (0UL - nb_bits) & nb_bits
  while sub != 0UL {
    let s2_next = s2_bits | sub
    if mask_to_gid[s2_next.to_int()] >= 0 && (s1_adj & s2_next) != 0UL {
      on_pair({ bits: s1_bits, }, { bits: s2_next, })
    }
    sub = (sub - nb_bits) & nb_bits
  }
  let new_excl = excl_bits | nb_bits
  let mut sub2 = (0UL - nb_bits) & nb_bits
  while sub2 != 0UL {
    vec_dphyp_cmp_rec(
      s1_bits,
      s1_adj,
      s2_bits | sub2,
      new_excl,
      adj_mask,
      mask_to_gid,
      on_pair,
    )
    sub2 = (sub2 - nb_bits) & nb_bits
  }
}

///|
fn vec_dphyp_emit_csg(
  s1_bits : UInt64,
  adj_mask : FixedArray[UInt64],
  mask_to_gid : FixedArray[Int32],
  on_pair : (@plan.RelSet, @plan.RelSet) -> Unit,
) -> Unit {
  let min_s1 = s1_bits.ctz()
  let prefix_excl = (1UL << (min_s1 + 1)) - 1UL
  let excl_bits = s1_bits | prefix_excl
  let s1_adj = adj_of_bits(s1_bits, adj_mask)
  let nb_bits = s1_adj & s1_bits.lnot() & excl_bits.lnot()
  if nb_bits == 0UL {
    return
  }
  // Iterate `v2` in `nb_bits` from highest set bit down to lowest!
  let mut rem = nb_bits
  while rem != 0UL {
    let v2 = 63 - rem.clz()
    let v2_bit = 1UL << v2
    rem = rem ^ v2_bit
    if (s1_adj & v2_bit) != 0UL {
      on_pair({ bits: s1_bits, }, { bits: v2_bit, })
    }
    let le_v2_mask = if v2 >= 63 {
      0xffffffffffffffffUL
    } else {
      (1UL << (v2 + 1)) - 1UL
    }
    let b_local = excl_bits | (nb_bits & le_v2_mask)
    vec_dphyp_cmp_rec(
      s1_bits, s1_adj, v2_bit, b_local, adj_mask, mask_to_gid, on_pair,
    )
  }
}

///|
fn vec_dphyp_csg_rec(
  s1_bits : UInt64,
  excl_bits : UInt64,
  adj_mask : FixedArray[UInt64],
  mask_to_gid : FixedArray[Int32],
  on_pair : (@plan.RelSet, @plan.RelSet) -> Unit,
) -> Unit {
  let nb_bits = adj_of_bits(s1_bits, adj_mask) &
    s1_bits.lnot() &
    excl_bits.lnot()
  if nb_bits == 0UL {
    return
  }
  let mut sub = (0UL - nb_bits) & nb_bits
  while sub != 0UL {
    let s_next = s1_bits | sub
    if mask_to_gid[s_next.to_int()] >= 0 {
      vec_dphyp_emit_csg(s_next, adj_mask, mask_to_gid, on_pair)
    }
    sub = (sub - nb_bits) & nb_bits
  }
  let new_excl = excl_bits | nb_bits
  let mut sub2 = (0UL - nb_bits) & nb_bits
  while sub2 != 0UL {
    vec_dphyp_csg_rec(s1_bits | sub2, new_excl, adj_mask, mask_to_gid, on_pair)
    sub2 = (sub2 - nb_bits) & nb_bits
  }
}

///|
fn collect_expr_rel_mask_fast(
  expr : @plan.BExpr,
  col_to_v : FixedArray[Int32],
) -> UInt64 {
  match expr {
    Col(cid) =>
      if cid.id >= 0 && cid.id < col_to_v.length() {
        let vi = col_to_v[cid.id]
        if vi >= 0 {
          1UL << vi
        } else {
          0UL
        }
      } else {
        0UL
      }
    Lit(_) | OuterCol(_) => 0UL
    Unary(inner, ..) => collect_expr_rel_mask_fast(inner, col_to_v)
    Binary(l, r, ..) =>
      collect_expr_rel_mask_fast(l, col_to_v) |
      collect_expr_rel_mask_fast(r, col_to_v)
    _ => {
      let cols : Map[@plan.ColId, Bool] = Map([])
      @plan.collect_col_ids(expr, cols)
      let mut m = 0UL
      for cid, _ in cols {
        if cid.id >= 0 && cid.id < col_to_v.length() {
          let vi = col_to_v[cid.id]
          if vi >= 0 {
            m = m | (1UL << vi)
          }
        }
      }
      m
    }
  }
}

///|
priv struct HolisticArenaInfo {
  leaf_ord_eq : FixedArray[Int32]
  leaf_ord_asc : FixedArray[Bool]
  min_sort_cost : FixedArray[Double]
}

///|
fn build_holistic_arena_info(
  ctx : VecArenaCtx,
  leaves : Array[
    (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey]),
  ],
) -> HolisticArenaInfo {
  let k = leaves.length()
  let leaf_ord_eq = FixedArray::make(k, -1)
  let leaf_ord_asc = FixedArray::make(k, true)
  for i in 0..<k {
    let ord = leaves[i].2
    if !ord.is_empty() {
      let cid = ord[0].col_id.id
      if cid >= 0 && cid < ctx.col_eq_root.length() {
        leaf_ord_eq[i] = ctx.col_eq_root[cid]
        leaf_ord_asc[i] = ord[0].asc
      }
    }
  }
  let ng = ctx.groups.length()
  let min_sort_cost = FixedArray::make(ng, 1.0e30)
  let arena_cap = ctx.mask_to_gid.length()
  for m_idx in 1..<arena_cap {
    let gid = ctx.mask_to_gid[m_idx]
    if gid >= 0 {
      let grp = ctx.groups[gid]
      let mut ms = approx_sort_cost(grp.est_rows)
      for expr in grp.exprs {
        match expr {
          VLeafScan(..) => ()
          VInnerJoin(left_gid~, right_gid~, ..) => {
            if min_sort_cost[left_gid] < ms {
              ms = min_sort_cost[left_gid]
            }
            if min_sort_cost[right_gid] < ms {
              ms = min_sort_cost[right_gid]
            }
          }
        }
      }
      min_sort_cost[gid] = ms
    }
  }
  { leaf_ord_eq, leaf_ord_asc, min_sort_cost, }
}

///|
fn group_may_deliver_naturally(
  ctx : VecArenaCtx,
  info_opt : HolisticArenaInfo?,
  gid : Int32,
  req_order : Array[@plan.SortKey],
) -> Bool {
  let info = match info_opt {
    Some(x) => x
    None => return true
  }
  if req_order.is_empty() {
    return true
  }
  let lead = req_order[0]
  if lead.col_id.id < 0 || lead.col_id.id >= ctx.col_eq_root.length() {
    return false
  }
  let target_eq = ctx.col_eq_root[lead.col_id.id]
  if req_order.length() > 1 {
    for j in 1..<req_order.length() {
      let cj = req_order[j].col_id.id
      if cj < 0 ||
        cj >= ctx.col_eq_root.length() ||
        ctx.col_eq_root[cj] != target_eq ||
        req_order[j].asc != lead.asc {
        return false
      }
    }
  }
  let mut bits = ctx.groups[gid].rel_set.bits
  while bits != 0UL {
    let i = bits.ctz()
    if info.leaf_ord_eq[i] == target_eq && info.leaf_ord_asc[i] == lead.asc {
      return true
    }
    bits = bits & (bits - 1UL)
  }
  false
}

///|
fn group_order_lb_cost(
  ctx : VecArenaCtx,
  info_opt : HolisticArenaInfo?,
  gid : Int32,
  req_order : Array[@plan.SortKey],
) -> Double {
  let info = match info_opt {
    Some(x) => x
    None => return ctx.groups[gid].lower_bound_cost
  }
  let base_lb = ctx.groups[gid].lower_bound_cost
  if group_may_deliver_naturally(ctx, info_opt, gid, req_order) {
    base_lb
  } else {
    base_lb + info.min_sort_cost[gid]
  }
}

///|
fn group_lead_order_lb_cost(
  ctx : VecArenaCtx,
  info_opt : HolisticArenaInfo?,
  gid : Int32,
  col_id : @plan.ColId,
  asc : Bool,
) -> Double {
  let info = match info_opt {
    Some(x) => x
    None => return ctx.groups[gid].lower_bound_cost
  }
  let grp = ctx.groups[gid]
  let base_lb = grp.lower_bound_cost
  if col_id.id >= 0 && col_id.id < ctx.col_eq_root.length() {
    let target_eq = ctx.col_eq_root[col_id.id]
    let mut bits = grp.rel_set.bits
    while bits != 0UL {
      let i = bits.ctz()
      if info.leaf_ord_eq[i] == target_eq && info.leaf_ord_asc[i] == asc {
        return base_lb
      }
      bits = bits & (bits - 1UL)
    }
  }
  base_lb + info.min_sort_cost[gid]
}

///|
fn optimize_group_holistic(
  ctx : VecArenaCtx,
  info : HolisticArenaInfo?,
  gid : Int32,
  req_order : Array[@plan.SortKey],
  cost_limit : Double,
) -> (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey])? raise @types.SqlOptError {
  let grp = ctx.groups[gid]
  let entry_lb = group_order_lb_cost(ctx, info, gid, req_order)
  if ctx.enable_pruning && entry_lb >= cost_limit {
    ctx.branches_pruned += 1
    return None
  }

  let mut cache_idx = -1
  if req_order.is_empty() &&
    !grp.winners.is_empty() &&
    grp.winners[0].req_order.is_empty() {
    cache_idx = 0
    match grp.winners[0].solved {
      Some(win) =>
        return if win.0.cost().total_cost < cost_limit {
          Some(win)
        } else {
          None
        }
      None =>
        if ctx.enable_pruning && cost_limit <= grp.winners[0].failed_bound {
          ctx.branches_pruned += 1
          return None
        }
    }
  } else {
    for i in 0..<grp.winners.length() {
      if order_spec_eq(grp.winners[i].req_order, req_order) {
        cache_idx = i
        match grp.winners[i].solved {
          Some(win) =>
            return if win.0.cost().total_cost < cost_limit {
              Some(win)
            } else {
              None
            }
          None =>
            if ctx.enable_pruning && cost_limit <= grp.winners[i].failed_bound {
              ctx.branches_pruned += 1
              return None
            }
        }
        break
      }
    }
  }
  if cache_idx < 0 {
    cache_idx = grp.winners.length()
    grp.winners.push({ req_order, solved: None, failed_bound: -1.0, })
  }

  ctx.tasks_explored += 1
  let mut best_cost = cost_limit
  let mut best_win : (
    @plan.PhysicalPlan,
    Array[@plan.ColMeta],
    Array[@plan.SortKey],
  )? = None

  let nexprs = grp.exprs.length()
  if nexprs == 1 {
    match grp.exprs[0] {
      VLeafScan(phys~, schema~, order~) =>
        match
          enforce_sort_order_uf(phys, schema, order, req_order, ctx.col_eq_root) {
          Some((enforced_p, deliv)) =>
            if enforced_p.cost().total_cost < best_cost {
              grp.winners[cache_idx].solved = Some((enforced_p, schema, deliv))
              return grp.winners[cache_idx].solved
            }
          None => ()
        }
      _ => ()
    }
  }

  let mut i0 = 0
  let mut i1 = 1
  let mut sorted_idxs : FixedArray[Int32] = []
  if nexprs == 2 {
    let s0 = match grp.exprs[0] {
      VLeafScan(phys~, ..) => phys.cost().total_cost
      VInnerJoin(left_gid~, right_gid~, ..) => {
        let lg = ctx.groups[left_gid]
        let rg = ctx.groups[right_gid]
        lg.lower_bound_cost +
        rg.lower_bound_cost +
        (lg.est_rows + rg.est_rows) * 0.6
      }
    }
    let s1 = match grp.exprs[1] {
      VLeafScan(phys~, ..) => phys.cost().total_cost
      VInnerJoin(left_gid~, right_gid~, ..) => {
        let lg = ctx.groups[left_gid]
        let rg = ctx.groups[right_gid]
        lg.lower_bound_cost +
        rg.lower_bound_cost +
        (lg.est_rows + rg.est_rows) * 0.6
      }
    }
    if s1 < s0 {
      i0 = 1
      i1 = 0
    }
  } else if nexprs > 2 {
    let scores = FixedArray::make(nexprs, 0.0)
    let idxs = FixedArray::make(nexprs, 0)
    for idx in 0..<nexprs {
      scores[idx] = match grp.exprs[idx] {
        VLeafScan(phys~, ..) => phys.cost().total_cost
        VInnerJoin(left_gid~, right_gid~, ..) => {
          let lg = ctx.groups[left_gid]
          let rg = ctx.groups[right_gid]
          lg.lower_bound_cost +
          rg.lower_bound_cost +
          (lg.est_rows + rg.est_rows) * 0.6
        }
      }
      idxs[idx] = idx
    }
    for i in 1..<nexprs {
      let cs = scores[i]
      let ci = idxs[i]
      let mut j = i - 1
      while j >= 0 && scores[j] > cs {
        scores[j + 1] = scores[j]
        idxs[j + 1] = idxs[j]
        j -= 1
      }
      scores[j + 1] = cs
      idxs[j + 1] = ci
    }
    sorted_idxs = idxs
  }

  for pos in 0..<nexprs {
    let expr_idx = if nexprs == 1 {
      0
    } else if nexprs == 2 {
      if pos == 0 {
        i0
      } else {
        i1
      }
    } else {
      sorted_idxs[pos]
    }
    let expr = grp.exprs[expr_idx]
    match expr {
      VLeafScan(phys~, schema~, order~) =>
        match
          enforce_sort_order_uf(phys, schema, order, req_order, ctx.col_eq_root) {
          Some((enforced_p, deliv)) =>
            if enforced_p.cost().total_cost < best_cost {
              best_cost = enforced_p.cost().total_cost
              best_win = Some((enforced_p, schema, deliv))
            }
          None => ()
        }
      VInnerJoin(
        left_gid~,
        right_gid~,
        cond~,
        lkeys_col~,
        rkeys_col~,
        is_pure_col_equi~,
        has_residual~,
      ) => {
        let lg = ctx.groups[left_gid]
        let rg = ctx.groups[right_gid]
        let min_loc = min_join_local_cost(lg.est_rows, rg.est_rows)
        if ctx.enable_pruning &&
          verified_join_prune(
            lg.lower_bound_cost,
            rg.lower_bound_cost,
            min_loc,
            best_cost,
          ) {
          ctx.branches_pruned += 1
          continue
        }

        let is_holistic = info is Some(_)
        let hj_side_ok = if is_holistic &&
          req_order.is_empty() &&
          is_pure_col_equi &&
          !has_residual {
          lg.est_rows < rg.est_rows ||
          (lg.est_rows == rg.est_rows && left_gid < right_gid)
        } else {
          lg.est_rows <= rg.est_rows * 1.25 || !req_order.is_empty()
        }
        if hj_side_ok {
          let budget_l = best_cost - rg.lower_bound_cost - min_loc
          match optimize_group_holistic(ctx, info, left_gid, [], budget_l) {
            Some((lp, lsch, l_ord)) => {
              let mut right_covers_req = !req_order.is_empty() &&
                lp.cost().est_rows < rg.est_rows
              if right_covers_req {
                for rk in req_order {
                  let cid_i = rk.col_id.id
                  if cid_i < 0 ||
                    cid_i >= ctx.col_to_v.length() ||
                    ctx.col_to_v[cid_i] < 0 ||
                    !rg.rel_set.contains_rel(ctx.col_to_v[cid_i]) {
                    right_covers_req = false
                    break
                  }
                }
              }
              let req_r_hj = if right_covers_req { req_order } else { [] }
              let budget_r = best_cost - lp.cost().total_cost - min_loc
              if !ctx.enable_pruning || rg.lower_bound_cost < budget_r {
                match
                  optimize_group_holistic(
                    ctx, info, right_gid, req_r_hj, budget_r,
                  ) {
                  Some((rp, rsch, r_ord)) => {
                    let lc = lp.cost()
                    let rc = rp.cost()
                    let mut post_pruned = false
                    if is_holistic && ctx.enable_pruning {
                      let build_left_hj = if is_pure_col_equi && !has_residual {
                        lc.est_rows < rc.est_rows
                      } else {
                        lc.est_rows <= rc.est_rows
                      }
                      let build_rows_lb = if build_left_hj {
                        lc.est_rows
                      } else {
                        rc.est_rows
                      }
                      let probe_rows_lb = if build_left_hj {
                        rc.est_rows
                      } else {
                        lc.est_rows
                      }
                      let est_rows_lb = if grp.est_rows < 1.0 {
                        1.0
                      } else {
                        grp.est_rows
                      }
                      let local_lb = if is_pure_col_equi && !has_residual {
                        let probe_is_scan = if build_left_hj {
                          rp is PSeqScan(..)
                        } else {
                          lp is PSeqScan(..)
                        }
                        let rf = if probe_is_scan &&
                          build_rows_lb < probe_rows_lb * 0.85 {
                          let denom = if probe_rows_lb < 1.0 {
                            1.0
                          } else {
                            probe_rows_lb
                          }
                          let ratio = build_rows_lb / denom
                          let keep = if ratio < 0.08 {
                            0.08
                          } else if ratio > 0.85 {
                            0.85
                          } else {
                            ratio
                          }
                          probe_rows_lb * (0.20 + 0.85 * keep)
                        } else {
                          probe_rows_lb * 1.05
                        }
                        build_rows_lb * 1.35 + rf + est_rows_lb * 0.15
                      } else {
                        min_loc
                      }
                      let deliv_hj_lb = if build_left_hj {
                        r_ord
                      } else {
                        l_ord
                      }
                      let sort_lb = if !order_satisfies_uf(
                          deliv_hj_lb,
                          req_order,
                          ctx.col_eq_root,
                        ) {
                        approx_sort_cost(est_rows_lb)
                      } else {
                        0.0
                      }
                      if lc.total_cost + rc.total_cost + local_lb + sort_lb >=
                        best_cost {
                        ctx.branches_pruned += 1
                        post_pruned = true
                      }
                    }
                    if !post_pruned {
                      let mut skip_cand = false
                      if is_pure_col_equi && !has_residual {
                        let mut slots_ok = true
                        for ki in 0..<lkeys_col.length() {
                          if find_col_slot(lsch, lkeys_col[ki]) is None ||
                            find_col_slot(rsch, rkeys_col[ki]) is None {
                            slots_ok = false
                            break
                          }
                        }
                        if slots_ok {
                          let (tc, er, bl, _) = fast_pure_hash_join_cost(
                            lp,
                            rp,
                            grp.est_rows,
                          )
                          let deliv_pre = if bl { r_ord } else { l_ord }
                          let need_sort_pre = !order_satisfies_uf(
                            deliv_pre,
                            req_order,
                            ctx.col_eq_root,
                          )
                          let est_total_pre = tc +
                            (if need_sort_pre {
                              approx_sort_cost(er)
                            } else {
                              0.0
                            })
                          if est_total_pre >= best_cost {
                            skip_cand = true
                            if is_holistic {
                              ctx.branches_pruned += 1
                            }
                          }
                        }
                      }
                      if !skip_cand {
                        let cand : @plan.PhysicalPlan = if is_pure_col_equi &&
                          !has_residual {
                          match
                            build_fast_pure_hash_join(
                              lp,
                              rp,
                              lsch,
                              rsch,
                              lkeys_col,
                              rkeys_col,
                              grp.est_rows,
                            ) {
                            Some(fast_hj) => fast_hj
                            None => {
                              let eff_cond : @plan.BExpr? = match cond {
                                Some(c) => Some(c)
                                None =>
                                  if lkeys_col.is_empty() {
                                    None
                                  } else {
                                    let eqs : Array[@plan.BExpr] = []
                                    for ki in 0..<lkeys_col.length() {
                                      eqs.push(
                                        Binary(
                                          op=Eq,
                                          Col(lkeys_col[ki]),
                                          Col(rkeys_col[ki]),
                                        ),
                                      )
                                    }
                                    Some(@plan.combine_conjuncts(eqs))
                                  }
                              }
                              build_hash_or_nl_join(
                                lp,
                                rp,
                                lsch,
                                rsch,
                                if eff_cond is None {
                                  Cross
                                } else {
                                  Inner
                                },
                                eff_cond,
                                Some(grp.est_rows),
                                ctx.rec_sub,
                                allow_cbo=true,
                              )
                            }
                          }
                        } else {
                          let jkind : @sql.JoinKind = if cond is None {
                            Cross
                          } else {
                            Inner
                          }
                          build_hash_or_nl_join(
                            lp,
                            rp,
                            lsch,
                            rsch,
                            jkind,
                            cond,
                            Some(grp.est_rows),
                            ctx.rec_sub,
                            allow_cbo=true,
                          )
                        }
                        let deliv_hj = match cand {
                          PHashJoin(build_left=true, ..) => r_ord
                          PHashJoin(build_left=false, ..) => l_ord
                          _ => l_ord
                        }
                        let need_sort = !order_satisfies_uf(
                          deliv_hj,
                          req_order,
                          ctx.col_eq_root,
                        )
                        let est_total = cand.cost().total_cost +
                          (if need_sort {
                            approx_sort_cost(cand.cost().est_rows)
                          } else {
                            0.0
                          })
                        if !is_holistic || est_total < best_cost {
                          if need_sort {
                            let comb_sch : Array[@plan.ColMeta] = []
                            for c in lsch {
                              comb_sch.push(c)
                            }
                            for c in rsch {
                              comb_sch.push(c)
                            }
                            match
                              enforce_sort_order_uf(
                                cand,
                                comb_sch,
                                deliv_hj,
                                req_order,
                                ctx.col_eq_root,
                              ) {
                              Some((enforced_p, final_ord)) =>
                                if enforced_p.cost().total_cost < best_cost {
                                  best_cost = enforced_p.cost().total_cost
                                  best_win = Some(
                                    (enforced_p, comb_sch, final_ord),
                                  )
                                }
                              None => ()
                            }
                          } else if cand.cost().total_cost < best_cost {
                            let comb_sch : Array[@plan.ColMeta] = []
                            for c in lsch {
                              comb_sch.push(c)
                            }
                            for c in rsch {
                              comb_sch.push(c)
                            }
                            best_cost = cand.cost().total_cost
                            best_win = Some((cand, comb_sch, deliv_hj))
                          }
                        } else {
                          ctx.branches_pruned += 1
                        }
                      }
                    }
                  }
                  None => ()
                }
              } else {
                ctx.branches_pruned += 1
              }
            }
            None => ()
          }
        }

        let mj_side_ok = if !is_holistic ||
          has_residual ||
          req_order.length() > lkeys_col.length() {
          true
        } else {
          let lg_single = (lg.rel_set.bits & (lg.rel_set.bits - 1UL)) == 0UL
          let rg_single = (rg.rel_set.bits & (rg.rel_set.bits - 1UL)) == 0UL
          (rg_single && !lg_single) ||
          (lg_single == rg_single && left_gid < right_gid)
        }
        if is_pure_col_equi && !lkeys_col.is_empty() && mj_side_ok {
          let lead_asc = if !req_order.is_empty() &&
            uf_same_eq(req_order[0].col_id, lkeys_col[0], ctx.col_eq_root) {
            req_order[0].asc
          } else {
            true
          }
          let lg_ord_lb = group_lead_order_lb_cost(
            ctx,
            info,
            left_gid,
            lkeys_col[0],
            lead_asc,
          )
          let rg_ord_lb = group_lead_order_lb_cost(
            ctx,
            info,
            right_gid,
            rkeys_col[0],
            lead_asc,
          )
          let merge_local = (lg.est_rows + rg.est_rows) * 0.42 +
            grp.est_rows * 0.10
          if ctx.enable_pruning &&
            verified_join_prune(lg_ord_lb, rg_ord_lb, merge_local, best_cost) {
            ctx.branches_pruned += 1
          } else {
            let req_l : Array[@plan.SortKey] = []
            let req_r : Array[@plan.SortKey] = []
            let key_asc : Array[Bool] = []
            for k in 0..<lkeys_col.length() {
              let asc = if k == 0 { lead_asc } else { true }
              req_l.push({ col_id: lkeys_col[k], asc, })
              req_r.push({ col_id: rkeys_col[k], asc, })
              key_asc.push(asc)
            }
            let budget_l = best_cost - rg_ord_lb - merge_local
            match
              optimize_group_holistic(ctx, info, left_gid, req_l, budget_l) {
              Some((lp, lsch, l_ord)) => {
                let budget_r = best_cost - lp.cost().total_cost - merge_local
                match
                  optimize_group_holistic(ctx, info, right_gid, req_r, budget_r) {
                  Some((rp, rsch, _)) => {
                    let mj_cost = lp.cost().total_cost +
                      rp.cost().total_cost +
                      merge_local +
                      (if has_residual { grp.est_rows * 0.25 } else { 0.0 })
                    let mj_sort = if order_satisfies_uf(
                        l_ord,
                        req_order,
                        ctx.col_eq_root,
                      ) {
                      0.0
                    } else {
                      approx_sort_cost(grp.est_rows)
                    }
                    let mj_total = mj_cost + mj_sort
                    if ctx.enable_pruning &&
                      verified_sort_prune(mj_cost, mj_sort, best_cost) {
                      ctx.branches_pruned += 1
                    } else if !has_residual && mj_total >= best_cost {
                      ()
                    } else {
                      let lslots : Array[Int32] = []
                      let rslots : Array[Int32] = []
                      let mut slots_ok = true
                      for k in 0..<lkeys_col.length() {
                        match
                          (
                            find_col_slot(lsch, lkeys_col[k]),
                            find_col_slot(rsch, rkeys_col[k]),
                          ) {
                          (Some(ls), Some(rs)) => {
                            lslots.push(ls)
                            rslots.push(rs)
                          }
                          _ => slots_ok = false
                        }
                      }
                      if slots_ok {
                        let need_sort = mj_sort > 0.0
                        let mut comb_sch_opt : Array[@plan.ColMeta]? = None
                        if need_sort {
                          let cs : Array[@plan.ColMeta] = []
                          for c in lsch {
                            cs.push(c)
                          }
                          for c in rsch {
                            cs.push(c)
                          }
                          comb_sch_opt = Some(cs)
                        }
                        let res_p : @plan.PExpr? = if !has_residual {
                          None
                        } else {
                          let cs = match comb_sch_opt {
                            Some(cs) => cs
                            None => {
                              let ncs : Array[@plan.ColMeta] = []
                              for c in lsch {
                                ncs.push(c)
                              }
                              for c in rsch {
                                ncs.push(c)
                              }
                              comb_sch_opt = Some(ncs)
                              ncs
                            }
                          }
                          let (_, _, res_b) = extract_equi_join_keys(
                            cond, lsch, rsch,
                          )
                          match res_b {
                            Some(rb) =>
                              Some(@plan.compile_pexpr(rb, cs, ctx.rec_sub))
                            None => None
                          }
                        }
                        let res_cpu = match res_p {
                          Some(_) => grp.est_rows * 0.25
                          None => 0.0
                        }
                        let mj = @plan.PhysicalPlan::PMergeJoin(
                          left=lp,
                          right=rp,
                          kind=Inner,
                          left_keys=lslots,
                          right_keys=rslots,
                          key_asc~,
                          left_arity=lsch.length(),
                          right_arity=rsch.length(),
                          residual=res_p,
                          cost={
                            est_rows: grp.est_rows,
                            total_cost: lp.cost().total_cost +
                            rp.cost().total_cost +
                            merge_local +
                            res_cpu,
                          },
                        )
                        if need_sort {
                          let comb_sch = match comb_sch_opt {
                            Some(cs) => cs
                            None => []
                          }
                          match
                            enforce_sort_order_uf(
                              mj,
                              comb_sch,
                              l_ord,
                              req_order,
                              ctx.col_eq_root,
                            ) {
                            Some((enforced_p, final_ord)) =>
                              if enforced_p.cost().total_cost < best_cost {
                                best_cost = enforced_p.cost().total_cost
                                best_win = Some(
                                  (enforced_p, comb_sch, final_ord),
                                )
                              }
                            None => ()
                          }
                        } else if mj.cost().total_cost < best_cost {
                          let comb_sch = match comb_sch_opt {
                            Some(cs) => cs
                            None => {
                              let ncs : Array[@plan.ColMeta] = []
                              for c in lsch {
                                ncs.push(c)
                              }
                              for c in rsch {
                                ncs.push(c)
                              }
                              ncs
                            }
                          }
                          best_cost = mj.cost().total_cost
                          best_win = Some((mj, comb_sch, l_ord))
                        }
                      }
                    }
                  }
                  None => ()
                }
              }
              None => ()
            }
          }
        }
      }
    }
  }

  match best_win {
    Some(win) => {
      grp.winners[cache_idx].solved = Some(win)
      Some(win)
    }
    None => {
      if cost_limit > grp.winners[cache_idx].failed_bound {
        grp.winners[cache_idx].failed_bound = cost_limit
      }
      None
    }
  }
}

///|
fn compile_pexpr_fast(
  expr : @plan.BExpr,
  schema : Array[@plan.ColMeta],
  rec_sub : (@plan.LogicalPlan) -> @plan.PhysicalPlan raise @types.SqlOptError,
) -> @plan.PExpr raise @types.SqlOptError {
  match expr {
    Lit(v) => PLit(v)
    Col(cid) =>
      match find_col_slot(schema, cid) {
        Some(idx) => PSlot(idx)
        None =>
          raise @types.PlanError(
            "Unresolved ColId #" + cid.id.to_string() + " during slot lowering",
          )
      }
    OuterCol(cid) => POuter(cid)
    Unary(op~, e) => PUnary(op~, compile_pexpr_fast(e, schema, rec_sub))
    Binary(op~, l, r) =>
      PBinary(
        op~,
        compile_pexpr_fast(l, schema, rec_sub),
        compile_pexpr_fast(r, schema, rec_sub),
      )
    InList(expr=e, negated~, list~) => {
      let plist : Array[@plan.PExpr] = []
      for item in list {
        plist.push(compile_pexpr_fast(item, schema, rec_sub))
      }
      PInList(expr=compile_pexpr_fast(e, schema, rec_sub), negated~, list=plist)
    }
    CaseWhen(branches~, else_expr~) => {
      let pb : Array[(@plan.PExpr, @plan.PExpr)] = []
      for b in branches {
        pb.push(
          (
            compile_pexpr_fast(b.0, schema, rec_sub),
            compile_pexpr_fast(b.1, schema, rec_sub),
          ),
        )
      }
      let pel = match else_expr {
        Some(el) => Some(compile_pexpr_fast(el, schema, rec_sub))
        None => None
      }
      PCaseWhen(branches=pb, else_expr=pel)
    }
    Coalesce(args) => {
      let pargs : Array[@plan.PExpr] = []
      for a in args {
        pargs.push(compile_pexpr_fast(a, schema, rec_sub))
      }
      PCoalesce(pargs)
    }
    ExistsSubq(..) | InSubq(..) => @plan.compile_pexpr(expr, schema, rec_sub)
  }
}

///|
fn lookup_table_stats_fast(
  stats : @stats.StatsCatalog,
  table_name : String,
) -> @stats.TableStats? {
  match stats.tables.get(table_name) {
    Some(ts) => Some(ts)
    None => stats.tables.get(table_name.to_lower())
  }
}

///|
fn lookup_col_stats_fast(
  ts : @stats.TableStats,
  col_name : String,
) -> @stats.ColumnStats? {
  match ts.columns.get(col_name) {
    Some(cs) => Some(cs)
    None => ts.columns.get(col_name.to_lower())
  }
}

///|
fn find_col_idx_fast(tbl : @types.Table, base_col : String) -> Int32? {
  for i in 0..<tbl.columns.length() {
    if tbl.columns[i].name == base_col {
      return Some(i)
    }
  }
  tbl.find_column(base_col)
}

///|
fn lower_holistic_scan(
  table_name : String,
  table_alias : String,
  pushed_preds : Array[@plan.BExpr],
  out_cols : Array[@plan.ColMeta],
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  rec_sub : (@plan.LogicalPlan) -> @plan.PhysicalPlan raise @types.SqlOptError,
) -> (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey]) raise @types.SqlOptError {
  let tbl = match catalog.tables.get(table_name) {
    Some(t) => t
    None =>
      match catalog.get_table(table_name) {
        Some(t) => t
        None => raise @types.PlanError("Unknown table in scan: " + table_name)
      }
  }
  let ncols = out_cols.length()
  let col_indices : Array[Int32] = Array::make(ncols, 0)
  for i in 0..<ncols {
    match find_col_idx_fast(tbl, out_cols[i].base_col) {
      Some(idx) => col_indices[i] = idx
      None =>
        raise @types.PlanError(
          "Column not found in table " +
          table_name +
          ": " +
          out_cols[i].base_col,
        )
    }
  }

  let mut clustered_base_idx = -1
  let mut clustered_sample : @types.Value? = None
  let ts_opt = lookup_table_stats_fast(stats, table_name)
  match ts_opt {
    Some(ts) if ts.row_count == tbl.row_count() && ts.row_count > 0 =>
      if ts.col_by_idx.length() == tbl.columns.length() {
        for c_idx in 0..<tbl.columns.length() {
          match ts.col_by_idx[c_idx] {
            Some(cs) if cs.is_sorted_asc && cs.null_count == 0 => {
              clustered_base_idx = c_idx
              clustered_sample = cs.min_val
              break
            }
            _ => ()
          }
        }
      } else {
        for c_idx in 0..<tbl.columns.length() {
          let cname = tbl.columns[c_idx].name
          match lookup_col_stats_fast(ts, cname) {
            Some(cs) if cs.is_sorted_asc && cs.null_count == 0 => {
              clustered_base_idx = c_idx
              clustered_sample = cs.min_val
              break
            }
            _ => ()
          }
        }
      }
    _ => ()
  }

  let delivered : Array[@plan.SortKey] = []
  let mut clust_cid_opt : @plan.ColId? = None
  if clustered_base_idx >= 0 {
    for i in 0..<ncols {
      if col_indices[i] == clustered_base_idx {
        let cid = out_cols[i].col_id
        clust_cid_opt = Some(cid)
        delivered.push({ col_id: cid, asc: true, })
        break
      }
    }
  }

  // Zero-`Map` fast path when `pushed_preds` is empty (covers >60% of scans!)
  if pushed_preds.is_empty() {
    let nrows = match ts_opt {
      Some(ts) => ts.row_count.to_double()
      None => tbl.row_count().to_double()
    }
    let est_rows = if nrows <= 0.0 {
      0.0
    } else if nrows < 0.5 {
      0.5
    } else {
      nrows
    }
    let scan_range : @plan.ClusteredScanRange? = if clustered_base_idx >= 0 {
      Some({ base_col: clustered_base_idx, lo: None, hi: None, })
    } else {
      None
    }
    let sp = @plan.PhysicalPlan::PSeqScan(
      table_name~,
      table_alias~,
      col_indices~,
      pushed_preds=[],
      scan_range~,
      use_columnar=true,
      cost={ est_rows, total_cost: nrows * (0.8 + 0.02 * ncols.to_double()), },
    )
    return (sp, out_cols, delivered)
  }

  let fast_ts_opt = match ts_opt {
    Some(ts) if ts.col_by_idx.length() == tbl.columns.length() => Some(ts)
    _ => None
  }
  let mut schema_map_opt : Map[@plan.ColId, @plan.ColMeta]? = None
  let ordered_preds = if pushed_preds.length() == 1 || fast_ts_opt is Some(_) {
    pushed_preds
  } else {
    let sm : Map[@plan.ColId, @plan.ColMeta] = Map([])
    for c in out_cols {
      sm[c.col_id] = c
    }
    schema_map_opt = Some(sm)
    @stats.order_preds_by_selectivity(pushed_preds, stats, sm)
  }
  let mut scan_range : @plan.ClusteredScanRange? = None
  let mut residual_preds_opt : Array[@plan.BExpr]? = None
  let mut range_only_preds_opt : Array[@plan.BExpr]? = None
  if clustered_base_idx >= 0 {
    let residual_preds : Array[@plan.BExpr] = []
    let range_only_preds : Array[@plan.BExpr] = []
    let mut lo_b : (@types.Value, Bool)? = None
    let mut hi_b : (@types.Value, Bool)? = None
    for p in ordered_preds {
      let mut absorbed = false
      match clust_cid_opt {
        Some(ccid) => {
          let norm : (@sql.BinOp, @types.Value)? = match p {
            Binary(op=Eq | Lt | Le | Gt | Ge as op, Col(cid), Lit(v)) if cid ==
              ccid &&
              !(v is Null) => Some((op, v))
            Binary(op=Eq | Lt | Le | Gt | Ge as op, Lit(v), Col(cid)) if cid ==
              ccid &&
              !(v is Null) => {
              let flipped : @sql.BinOp = match op {
                Lt => Gt
                Le => Ge
                Gt => Lt
                Ge => Le
                _ => op
              }
              Some((flipped, v))
            }
            _ => None
          }
          match (norm, clustered_sample) {
            (Some((op, bv)), Some(sv)) if @types.sql_compare(sv, bv) is Some(_) => {
              absorbed = true
              match op {
                Eq => {
                  lo_b = tighten_lower_bound(lo_b, bv, true)
                  hi_b = tighten_upper_bound(hi_b, bv, true)
                }
                Gt => lo_b = tighten_lower_bound(lo_b, bv, false)
                Ge => lo_b = tighten_lower_bound(lo_b, bv, true)
                Lt => hi_b = tighten_upper_bound(hi_b, bv, false)
                Le => hi_b = tighten_upper_bound(hi_b, bv, true)
                _ => absorbed = false
              }
            }
            _ => ()
          }
        }
        None => ()
      }
      if !absorbed {
        residual_preds.push(p)
      } else {
        range_only_preds.push(p)
      }
    }
    residual_preds_opt = Some(residual_preds)
    range_only_preds_opt = Some(range_only_preds)
    scan_range = Some({ base_col: clustered_base_idx, lo: lo_b, hi: hi_b, })
  }

  let ppreds : Array[@plan.PExpr] = []
  match residual_preds_opt {
    Some(residual_preds) =>
      for p in residual_preds {
        ppreds.push(compile_pexpr_fast(p, out_cols, rec_sub))
      }
    None =>
      for p in ordered_preds {
        ppreds.push(compile_pexpr_fast(p, out_cols, rec_sub))
      }
  }
  match fast_ts_opt {
    Some(ts) if ppreds.length() > 1 => {
      let np_s = ppreds.length()
      let sels = FixedArray::make(np_s, 1.0)
      for pi in 0..<np_s {
        sels[pi] = @stats.estimate_single_scan_pexpr_fast(
          ppreds[pi],
          ts,
          col_indices,
        )
      }
      for i in 1..<np_s {
        let cs = sels[i]
        let cp = ppreds[i]
        let mut j = i - 1
        while j >= 0 && sels[j] > cs {
          sels[j + 1] = sels[j]
          ppreds[j + 1] = ppreds[j]
          j -= 1
        }
        sels[j + 1] = cs
        ppreds[j + 1] = cp
      }
    }
    _ => ()
  }
  let nrows = match ts_opt {
    Some(ts) => ts.row_count.to_double()
    None => tbl.row_count().to_double()
  }
  let (sel, rsel) = match fast_ts_opt {
    Some(ts) =>
      match range_only_preds_opt {
        Some(range_only_preds) if !range_only_preds.is_empty() => {
          let all_ppreds : Array[@plan.PExpr] = []
          let range_ppreds : Array[@plan.PExpr] = []
          for pp in ppreds {
            all_ppreds.push(pp)
          }
          for rp in range_only_preds {
            let prp = compile_pexpr_fast(rp, out_cols, rec_sub)
            all_ppreds.push(prp)
            range_ppreds.push(prp)
          }
          (
            @stats.estimate_scan_conjuncts_selectivity_fast(
              all_ppreds, ts, col_indices,
            ),
            @stats.estimate_scan_conjuncts_selectivity_fast(
              range_ppreds, ts, col_indices,
            ),
          )
        }
        _ =>
          (
            @stats.estimate_scan_conjuncts_selectivity_fast(
              ppreds, ts, col_indices,
            ),
            1.0,
          )
      }
    None => {
      let sm = match schema_map_opt {
        Some(m) => m
        None => {
          let m : Map[@plan.ColId, @plan.ColMeta] = Map([])
          for c in out_cols {
            m[c.col_id] = c
          }
          m
        }
      }
      let s = @stats.estimate_conjuncts_selectivity(ordered_preds, stats, sm)
      let rs = match range_only_preds_opt {
        Some(range_only_preds) if !range_only_preds.is_empty() =>
          @stats.estimate_conjuncts_selectivity(range_only_preds, stats, sm)
        _ => 1.0
      }
      (s, rs)
    }
  }
  let raw_out = nrows * sel
  let est_rows = if nrows <= 0.0 {
    0.0
  } else if raw_out < 0.5 {
    0.5
  } else {
    raw_out
  }
  let width_cost = 0.02 * ncols.to_double()
  let final_cost : @plan.PlanCost = match scan_range {
    Some(sr) if sr.lo is Some(_) || sr.hi is Some(_) => {
      let touched = if nrows * rsel < 1.0 { 1.0 } else { nrows * rsel }
      {
        est_rows,
        total_cost: 3.0 +
        touched * (0.8 + width_cost + 0.15 * ppreds.length().to_double()),
      }
    }
    _ =>
      {
        est_rows,
        total_cost: nrows *
        (0.8 + width_cost + 0.15 * ordered_preds.length().to_double()),
      }
  }
  let sp = @plan.PhysicalPlan::PSeqScan(
    table_name~,
    table_alias~,
    col_indices~,
    pushed_preds=ppreds,
    scan_range~,
    use_columnar=true,
    cost=final_cost,
  )
  (sp, out_cols, delivered)
}

///|
fn build_holistic_arena_ctx(
  leaves : Array[
    (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey]),
  ],
  raw_conjuncts : Array[@plan.BExpr],
  stats : @stats.StatsCatalog,
  rec_sub : (@plan.LogicalPlan) -> @plan.PhysicalPlan raise @types.SqlOptError,
  enable_pruning : Bool,
  use_holistic : Bool,
) -> (VecArenaCtx, HolisticArenaInfo?, Int32) raise @types.SqlOptError {
  let k = leaves.length()
  let mut max_cid = 0
  for i in 0..<k {
    for c in leaves[i].1 {
      if c.col_id.id > max_cid {
        max_cid = c.col_id.id
      }
    }
  }
  let col_to_v = FixedArray::make(max_cid + 1, -1)
  let col_ndv = FixedArray::make(max_cid + 1, 10.0)
  let mut schema_map_opt : Map[@plan.ColId, @plan.ColMeta]? = None
  for i in 0..<k {
    let lcols = leaves[i].1
    match leaves[i].0 {
      PSeqScan(table_name~, col_indices~, ..) =>
        match lookup_table_stats_fast(stats, table_name) {
          Some(ts) if ts.col_by_idx.length() > 0 =>
            for j in 0..<lcols.length() {
              let c = lcols[j]
              if c.col_id.id >= 0 {
                col_to_v[c.col_id.id] = i
                let bci = if j < col_indices.length() {
                  col_indices[j]
                } else {
                  -1
                }
                let cs_opt = if bci >= 0 && bci < ts.col_by_idx.length() {
                  ts.col_by_idx[bci]
                } else {
                  lookup_col_stats_fast(ts, c.base_col)
                }
                match cs_opt {
                  Some(cs) => {
                    let d = cs.ndv.to_double()
                    col_ndv[c.col_id.id] = if d < 1.0 { 1.0 } else { d }
                  }
                  None => ()
                }
              }
            }
          Some(ts) =>
            for c in lcols {
              if c.col_id.id >= 0 {
                col_to_v[c.col_id.id] = i
                match lookup_col_stats_fast(ts, c.base_col) {
                  Some(cs) => {
                    let d = cs.ndv.to_double()
                    col_ndv[c.col_id.id] = if d < 1.0 { 1.0 } else { d }
                  }
                  None => ()
                }
              }
            }
          None =>
            for c in lcols {
              if c.col_id.id >= 0 {
                col_to_v[c.col_id.id] = i
              }
            }
        }
      _ =>
        for c in lcols {
          if c.col_id.id >= 0 {
            col_to_v[c.col_id.id] = i
            match lookup_table_stats_fast(stats, c.base_table) {
              Some(ts) =>
                match lookup_col_stats_fast(ts, c.base_col) {
                  Some(cs) => {
                    let d = cs.ndv.to_double()
                    col_ndv[c.col_id.id] = if d < 1.0 { 1.0 } else { d }
                  }
                  None => ()
                }
              None => ()
            }
          }
        }
    }
  }
  let get_schema_map = fn() -> Map[@plan.ColId, @plan.ColMeta] {
    match schema_map_opt {
      Some(m) => m
      None => {
        let m : Map[@plan.ColId, @plan.ColMeta] = Map([])
        for i in 0..<k {
          for c in leaves[i].1 {
            m[c.col_id] = c
          }
        }
        schema_map_opt = Some(m)
        m
      }
    }
  }

  let closed = infer_transitive_predicates_fast(raw_conjuncts, max_cid)
  let eq_pairs : Array[(@plan.ColId, @plan.ColId)] = []
  let preds : Array[JoinPredicate] = []
  let adj_mask = FixedArray::make(k, 0UL)
  let hyper_edges : Array[HyperEdge] = []
  let mut has_hyper = false
  let mut leaf_extra_opt : Array[Array[@plan.BExpr]]? = None

  for p in closed {
    match p {
      Binary(op=Eq, Col(a), Col(b)) if a != b => eq_pairs.push((a, b))
      _ => ()
    }
    let m_bits = collect_expr_rel_mask_fast(p, col_to_v)
    let rmask : @plan.RelSet = { bits: m_bits, }
    let deg = rmask.count()
    if deg <= 1 {
      let vi = if deg == 1 { m_bits.ctz() } else { 0 }
      let le = match leaf_extra_opt {
        Some(a) => a
        None => {
          let a : Array[Array[@plan.BExpr]] = Array::makei(k, fn(_) { [] })
          leaf_extra_opt = Some(a)
          a
        }
      }
      le[vi].push(p)
    } else if deg >= 2 {
      let mut dup = false
      for ex in preds {
        if @plan.bexpr_eq(ex.expr, p) {
          dup = true
          break
        }
      }
      if dup {
        continue
      }
      preds.push({ rel_mask: rmask, expr: p, })
      if deg == 2 {
        let u = m_bits.ctz()
        let v = (m_bits & (m_bits - 1UL)).ctz()
        adj_mask[u] = adj_mask[u] | (1UL << v)
        adj_mask[v] = adj_mask[v] | (1UL << u)
        hyper_edges.push({
          u_set: @plan.RelSet::singleton(u),
          v_set: @plan.RelSet::singleton(v),
        })
      } else {
        has_hyper = true
        let elems = relset_elements_asc(rmask)
        let rest_len = if deg - 1 > 8 { 8 } else { deg - 1 }
        let full_sub = (1 << rest_len) - 1
        for sub_mask in 0..<full_sub {
          let mut u_set = @plan.RelSet::singleton(elems[0])
          for b in 0..<rest_len {
            if ((sub_mask >> b) & 1) != 0 {
              u_set = u_set.union(@plan.RelSet::singleton(elems[1 + b]))
            }
          }
          let v_set = rmask.diff(u_set)
          if !v_set.is_empty() {
            hyper_edges.push({ u_set, v_set, })
          }
        }
      }
    }
  }
  match leaf_extra_opt {
    Some(le) =>
      for vi in 0..<k {
        if !le[vi].is_empty() {
          let (lp, lsch, lord) = leaves[vi]
          let comb = @plan.combine_conjuncts(le[vi])
          let ppred = compile_pexpr_fast(comb, lsch, rec_sub)
          let cc = lp.cost()
          let fp = @plan.PhysicalPlan::PFilter(input=lp, pred=ppred, cost={
            est_rows: cc.est_rows * 0.5,
            total_cost: cc.total_cost + cc.est_rows * 0.2,
          })
          leaves[vi] = (fp, lsch, lord)
        }
      }
    None => ()
  }

  let col_eq_root = FixedArray::make(max_cid + 1, 0)
  for ci in 0..<=max_cid {
    col_eq_root[ci] = ci
  }
  for ep in eq_pairs {
    if ep.0.id >= 0 && ep.0.id <= max_cid && ep.1.id >= 0 && ep.1.id <= max_cid {
      let mut ra = ep.0.id
      while col_eq_root[ra] != ra {
        ra = col_eq_root[ra]
      }
      let mut rb = ep.1.id
      while col_eq_root[rb] != rb {
        rb = col_eq_root[rb]
      }
      if ra != rb {
        if ra < rb {
          col_eq_root[rb] = ra
        } else {
          col_eq_root[ra] = rb
        }
      }
    }
  }
  for ci in 0..<=max_cid {
    let mut r = ci
    while col_eq_root[r] != r {
      r = col_eq_root[r]
    }
    col_eq_root[ci] = r
  }

  let arena_cap = 1 << k
  let ctx : VecArenaCtx = {
    groups: [],
    mask_to_gid: FixedArray::make(arena_cap, -1),
    col_to_v,
    col_eq_root,
    rec_sub,
    enable_pruning,
    total_exprs: 0,
    tasks_explored: 0,
    branches_pruned: 0,
  }
  let mut mask_schema_opt : FixedArray[Array[@plan.ColMeta]]? = None
  let ensure_mask_schema = fn(mask_idx : Int32) -> Array[@plan.ColMeta] {
    let ms = match mask_schema_opt {
      Some(arr) => arr
      None => {
        let arr : FixedArray[Array[@plan.ColMeta]] = FixedArray::make(
          arena_cap,
          [],
        )
        for i in 0..<k {
          arr[1 << i] = leaves[i].1
        }
        mask_schema_opt = Some(arr)
        arr
      }
    }
    if !ms[mask_idx].is_empty() {
      ms[mask_idx]
    } else {
      let comb : Array[@plan.ColMeta] = []
      for i in 0..<k {
        if ((mask_idx >> i) & 1) != 0 {
          for c in leaves[i].1 {
            comb.push(c)
          }
        }
      }
      ms[mask_idx] = comb
      comb
    }
  }

  for i in 0..<k {
    let rs = @plan.RelSet::singleton(i)
    let gid = ctx.get_or_create_group(rs)
    let (lp, lsch, lord) = leaves[i]
    ctx.groups[gid].est_rows = lp.cost().est_rows
    ctx.groups[gid].lower_bound_cost = lp.cost().total_cost
    ctx.groups[gid].exprs.push(VLeafScan(phys=lp, schema=lsch, order=lord))
    ctx.total_exprs += 1
  }

  if k == 1 {
    let info = if use_holistic {
      Some(build_holistic_arena_info(ctx, leaves))
    } else {
      None
    }
    return (ctx, info, 0)
  }

  let add_memo_pair = fn(s1 : @plan.RelSet, s2 : @plan.RelSet) -> Unit {
    let idx1 = s1.bits.to_int()
    let idx2 = s2.bits.to_int()
    let g1 = ctx.mask_to_gid[idx1]
    let g2 = ctx.mask_to_gid[idx2]
    if g1 < 0 || g2 < 0 {
      return
    }
    let s_union = s1.union(s2)
    let idx_u = s_union.bits.to_int()
    let fast_lk_cids : Array[@plan.ColId] = []
    let fast_rk_cids : Array[@plan.ColId] = []
    let mut app_opt : Array[@plan.BExpr]? = None
    let mut all_pure_col_eq = true
    for jp in preds {
      if jp.rel_mask.is_subset_of(s_union) &&
        !jp.rel_mask.is_subset_of(s1) &&
        !jp.rel_mask.is_subset_of(s2) {
        if all_pure_col_eq {
          match jp.expr {
            Binary(op=Eq, Col(a), Col(b)) => {
              let va = ctx.col_to_v[a.id]
              let vb = ctx.col_to_v[b.id]
              if s1.contains_rel(va) && s2.contains_rel(vb) {
                fast_lk_cids.push(a)
                fast_rk_cids.push(b)
              } else if s1.contains_rel(vb) && s2.contains_rel(va) {
                fast_lk_cids.push(b)
                fast_rk_cids.push(a)
              } else {
                all_pure_col_eq = false
              }
            }
            _ => all_pure_col_eq = false
          }
        }
        if !all_pure_col_eq {
          let arr = match app_opt {
            Some(a) => a
            None => {
              let a : Array[@plan.BExpr] = []
              for ki in 0..<fast_lk_cids.length() {
                a.push(
                  Binary(op=Eq, Col(fast_lk_cids[ki]), Col(fast_rk_cids[ki])),
                )
              }
              app_opt = Some(a)
              a
            }
          }
          arr.push(jp.expr)
        }
      }
    }
    let jcond : @plan.BExpr? = match app_opt {
      Some(arr) if !arr.is_empty() => Some(@plan.combine_conjuncts(arr))
      _ => None
    }
    let jkind : @sql.JoinKind = if all_pure_col_eq && !fast_lk_cids.is_empty() {
      Inner
    } else if jcond is None {
      Cross
    } else {
      Inner
    }
    let is_new = ctx.mask_to_gid[idx_u] < 0
    let gu = ctx.get_or_create_group(s_union)

    let (lkc_12, rkc_12, pure_12, has_res_12) = if all_pure_col_eq &&
      !fast_lk_cids.is_empty() {
      if is_new {
        let mut eq_sel = 1.0
        for ki in 0..<fast_lk_cids.length() {
          let nl = col_ndv[fast_lk_cids[ki].id]
          let nr = col_ndv[fast_rk_cids[ki].id]
          let dom = if nl > nr { nl } else { nr }
          eq_sel *= 1.0 / (if dom < 1.0 { 1.0 } else { dom })
        }
        let lr = ctx.groups[g1].est_rows
        let rr = ctx.groups[g2].est_rows
        let raw_u = lr * rr * eq_sel
        ctx.groups[gu].est_rows = if raw_u < 0.5 && lr > 0.0 {
          0.5
        } else {
          raw_u
        }
        ctx.groups[gu].lower_bound_cost = 1.0e30
      }
      (fast_lk_cids, fast_rk_cids, true, false)
    } else {
      let sch1 = ensure_mask_schema(idx1)
      let sch2 = ensure_mask_schema(idx2)
      let (lk12, rk12, res12) = extract_equi_join_keys(jcond, sch1, sch2)
      if is_new {
        let est_u = @stats.estimate_join_cardinality(
          ctx.groups[g1].est_rows,
          ctx.groups[g2].est_rows,
          lk12,
          rk12,
          res12,
          jkind,
          stats,
          get_schema_map(),
        )
        ctx.groups[gu].est_rows = est_u
        ctx.groups[gu].lower_bound_cost = 1.0e30
      }
      let (lkc, rkc, pure) = extract_pure_col_keys(lk12, rk12)
      (lkc, rkc, pure, res12 is Some(_))
    }

    let cand_lb = ctx.groups[g1].lower_bound_cost +
      ctx.groups[g2].lower_bound_cost +
      min_join_local_cost(ctx.groups[g1].est_rows, ctx.groups[g2].est_rows)
    if cand_lb < ctx.groups[gu].lower_bound_cost {
      ctx.groups[gu].lower_bound_cost = cand_lb
    }
    ctx.groups[gu].exprs.push(
      VInnerJoin(
        left_gid=g1,
        right_gid=g2,
        cond=jcond,
        lkeys_col=lkc_12,
        rkeys_col=rkc_12,
        is_pure_col_equi=pure_12,
        has_residual=has_res_12,
      ),
    )
    ctx.groups[gu].exprs.push(
      VInnerJoin(
        left_gid=g2,
        right_gid=g1,
        cond=jcond,
        lkeys_col=rkc_12,
        rkeys_col=lkc_12,
        is_pure_col_equi=pure_12,
        has_residual=has_res_12,
      ),
    )
    ctx.total_exprs += 2
  }

  if !has_hyper {
    let mut v = k - 1
    while v >= 0 {
      let sv = 1UL << v
      let pref = (1UL << (v + 1)) - 1UL
      vec_dphyp_emit_csg(sv, adj_mask, ctx.mask_to_gid, add_memo_pair)
      vec_dphyp_csg_rec(sv, pref, adj_mask, ctx.mask_to_gid, add_memo_pair)
      v -= 1
    }
  } else {
    let known_map : Map[@plan.RelSet, Int32] = Map([])
    for i in 0..<k {
      let rs = @plan.RelSet::singleton(i)
      known_map[rs] = ctx.mask_to_gid[rs.bits.to_int()]
    }
    populate_memo_dphyp(k, hyper_edges, known_map, fn(s1, s2) {
      add_memo_pair(s1, s2)
      let su = s1.union(s2)
      known_map[su] = ctx.mask_to_gid[su.bits.to_int()]
    })
  }

  let full_bits = (1UL << k) - 1UL
  if ctx.mask_to_gid[full_bits.to_int()] < 0 {
    let mut rem : @plan.RelSet = { bits: full_bits, }
    let comps : Array[@plan.RelSet] = []
    while !rem.is_empty() {
      let seed = lowest_rel_idx(rem)
      let mut best_sub = @plan.RelSet::singleton(seed)
      let mut best_cnt = 1
      for m_idx in 1..<arena_cap {
        if ctx.mask_to_gid[m_idx] >= 0 {
          let m_rs : @plan.RelSet = {
            bits: m_idx.reinterpret_as_uint().to_uint64(),
          }
          if m_rs.contains_rel(seed) &&
            m_rs.is_subset_of(rem) &&
            m_rs.count() > best_cnt {
            best_sub = m_rs
            best_cnt = m_rs.count()
          }
        }
      }
      comps.push(best_sub)
      rem = rem.diff(best_sub)
    }
    let mut acc = comps[0]
    for idx in 1..<comps.length() {
      add_memo_pair(acc, comps[idx])
      acc = acc.union(comps[idx])
    }
  }

  let root_gid = ctx.mask_to_gid[full_bits.to_int()]
  if root_gid < 0 {
    raise @types.PlanError("Holistic Arena Memo missing root group")
  }
  let info = if use_holistic {
    Some(build_holistic_arena_info(ctx, leaves))
  } else {
    None
  }
  (ctx, info, root_gid)
}

///|
/// Optimize a rewritten logical plan in `O7_HolisticFusion` using order-aware sort-enforced
/// Cascades pruning and native `#valtype` arena lowering across all join kinds.

///|
/// Optimize a rewritten logical plan in `O5_Vectorized` using the `#valtype` flat-array
/// Cascades Memo Arena (`k <= 12`) and marking the winning physical pipeline columnar.
pub fn optimize_vectorized(
  plan : @plan.LogicalPlan,
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  req_order~ : Array[@plan.SortKey] = [],
  limit_hint~ : Int32? = None,
  enable_pruning~ : Bool = true,
) -> CascadesPlanResult raise @types.SqlOptError {
  let cr = optimize_holistic_core(
    plan,
    catalog,
    stats,
    req_order~,
    limit_hint~,
    enable_pruning~,
    use_holistic=false,
  )
  { ..cr, physical: mark_plan_columnar(cr.physical), }
}

///|
/// Optimize a rewritten logical plan in `O7_HolisticFusion` using order-aware sort-enforced
/// Cascades pruning and native `#valtype` arena lowering across all join kinds.
pub fn optimize_holistic(
  plan : @plan.LogicalPlan,
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  req_order~ : Array[@plan.SortKey] = [],
  limit_hint~ : Int32? = None,
  enable_pruning~ : Bool = true,
) -> CascadesPlanResult raise @types.SqlOptError {
  optimize_holistic_core(
    plan,
    catalog,
    stats,
    req_order~,
    limit_hint~,
    enable_pruning~,
    use_holistic=true,
  )
}

///|
fn optimize_holistic_core(
  plan : @plan.LogicalPlan,
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  req_order~ : Array[@plan.SortKey] = [],
  limit_hint~ : Int32? = None,
  enable_pruning~ : Bool = true,
  use_holistic~ : Bool = true,
) -> CascadesPlanResult raise @types.SqlOptError {
  let rec_sub = fn(
    sub : @plan.LogicalPlan,
  ) -> @plan.PhysicalPlan raise @types.SqlOptError {
    if use_holistic {
      let rw = rewrite_and_pushdown_fast(sub, scan_max_col_id_plan(sub, 0))
      optimize_holistic(rw, catalog, stats, enable_pruning~).physical
    } else {
      let rw = pushdown_semi_anti_joins(rewrite_logical(sub))
      optimize_vectorized(rw, catalog, stats, enable_pruning~).physical
    }
  }
  let empty_eq : Array[(@plan.ColId, @plan.ColId)] = []
  match plan {
    LSingleRow(out_cols~) =>
      {
        physical: PSingleRow(cost=@plan.PlanCost::zero()),
        schema: out_cols,
        delivered_order: [],
        memo_groups: 0,
        memo_exprs: 0,
        tasks_explored: 1,
        branches_pruned: 0,
      }
    LScan(table_name~, table_alias~, pushed_preds~, out_cols~, ..) => {
      let (sp, sch, deliv) = if use_holistic {
        lower_holistic_scan(
          table_name, table_alias, pushed_preds, out_cols, catalog, stats, rec_sub,
        )
      } else {
        lower_cascades_scan(
          table_name, table_alias, pushed_preds, out_cols, catalog, stats, rec_sub,
        )
      }
      let (final_p, final_ord) = match
        enforce_sort_order(sp, sch, deliv, req_order, empty_eq) {
        Some(x) => x
        None => (sp, deliv)
      }
      {
        physical: final_p,
        schema: sch,
        delivered_order: final_ord,
        memo_groups: 1,
        memo_exprs: 1,
        tasks_explored: 1,
        branches_pruned: 0,
      }
    }
    LFilter(input~, pred~, ..) => {
      let child = optimize_holistic_core(
        input,
        catalog,
        stats,
        req_order~,
        enable_pruning~,
        use_holistic~,
      )
      let ppred = compile_pexpr_fast(pred, child.schema, rec_sub)
      let mut has_base_col = false
      for c in child.schema {
        if c.base_table != "" {
          has_base_col = true
          break
        }
      }
      let sel = if !has_base_col {
        match pred {
          Binary(op=Or, _, _) => 0.55
          Unary(op=IsNotNull, _) => 0.95
          Unary(op=IsNull, _) => 0.05
          Lit(Bool(false)) | Lit(Null) => 0.0
          Lit(Bool(true)) => 1.0
          _ => 0.33
        }
      } else {
        let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
        for c in child.schema {
          schema_map[c.col_id] = c
        }
        @stats.estimate_expr_selectivity(pred, stats, schema_map)
      }
      let cc = child.physical.cost()
      let est_rows = if cc.est_rows * sel < 0.5 && cc.est_rows > 0.0 {
        0.5
      } else {
        cc.est_rows * sel
      }
      let fp = @plan.PhysicalPlan::PFilter(input=child.physical, pred=ppred, cost={
        est_rows,
        total_cost: cc.total_cost + cc.est_rows * 0.2,
      })
      { ..child, physical: fp, }
    }
    LProject(input~, exprs~, out_cols~) => {
      let child_req : Array[@plan.SortKey] = []
      let mut map_ok = true
      for rk in req_order {
        let mut found_in : @plan.ColId? = None
        for pair in exprs {
          if pair.0 == rk.col_id {
            match pair.1 {
              Col(in_cid) => found_in = Some(in_cid)
              _ => ()
            }
            break
          }
        }
        match found_in {
          Some(ic) => child_req.push({ col_id: ic, asc: rk.asc, })
          None => {
            map_ok = false
            break
          }
        }
      }
      let eff_child_req = if map_ok { child_req } else { [] }
      let forward_limit = if req_order.is_empty() || map_ok {
        limit_hint
      } else {
        None
      }
      let child = optimize_holistic_core(
        input,
        catalog,
        stats,
        req_order=eff_child_req,
        limit_hint=forward_limit,
        enable_pruning~,
        use_holistic~,
      )
      let proj_deliv : Array[@plan.SortKey] = []
      for ck in child.delivered_order {
        let mut mapped_out : @plan.ColId? = None
        for pair in exprs {
          match pair.1 {
            Col(ic) if ic == ck.col_id => {
              mapped_out = Some(pair.0)
              break
            }
            _ => ()
          }
        }
        match mapped_out {
          Some(oc) => proj_deliv.push({ col_id: oc, asc: ck.asc, })
          None => break
        }
      }
      let pexprs : Array[@plan.PExpr] = Array::make(exprs.length(), PLit(Null))
      for i in 0..<exprs.length() {
        pexprs[i] = compile_pexpr_fast(exprs[i].1, child.schema, rec_sub)
      }
      let cc = child.physical.cost()
      let pp = @plan.PhysicalPlan::PProject(
        input=child.physical,
        exprs=pexprs,
        cost={
          est_rows: cc.est_rows,
          total_cost: cc.total_cost +
          cc.est_rows * 0.04 * pexprs.length().to_double(),
        },
      )
      let (final_p, final_ord) = match
        enforce_sort_order(pp, out_cols, proj_deliv, req_order, empty_eq) {
        Some(x) => x
        None => (pp, proj_deliv)
      }
      {
        ..child,
        physical: final_p,
        schema: out_cols,
        delivered_order: final_ord,
      }
    }
    LSort(input~, items~, ..) => {
      let sort_req : Array[@plan.SortKey] = []
      let mut all_cols = true
      for it in items {
        match it.expr {
          Col(cid) => sort_req.push({ col_id: cid, asc: it.asc, })
          _ => {
            all_cols = false
            break
          }
        }
      }
      if all_cols && !sort_req.is_empty() {
        let can_push_limit = match input {
          LAggregate(group_keys~, ..) if !group_keys.is_empty() => {
            let mut covered = true
            for sk in sort_req {
              let mut found_gk = false
              for gk in group_keys {
                if gk.0 == sk.col_id && gk.1 is Col(_) {
                  found_gk = true
                  break
                }
              }
              if !found_gk {
                covered = false
                break
              }
            }
            covered
          }
          _ => false
        }
        let child = optimize_holistic_core(
          input,
          catalog,
          stats,
          req_order=sort_req,
          limit_hint=if can_push_limit { limit_hint } else { None },
          enable_pruning~,
          use_holistic~,
        )
        if order_satisfies(child.delivered_order, sort_req, empty_eq) {
          return child
        }
        let pitems : Array[@plan.PSortItem] = []
        for it in items {
          pitems.push({
            expr: compile_pexpr_fast(it.expr, child.schema, rec_sub),
            asc: it.asc,
          })
        }
        let cc = child.physical.cost()
        let sp = @plan.PhysicalPlan::PSort(input=child.physical, items=pitems, cost={
          est_rows: cc.est_rows,
          total_cost: cc.total_cost + approx_sort_cost(cc.est_rows),
        })
        return { ..child, physical: sp, delivered_order: sort_req, }
      }
      let child = optimize_holistic_core(
        input,
        catalog,
        stats,
        req_order=[],
        enable_pruning~,
        use_holistic~,
      )
      let pitems : Array[@plan.PSortItem] = []
      for it in items {
        pitems.push({
          expr: compile_pexpr_fast(it.expr, child.schema, rec_sub),
          asc: it.asc,
        })
      }
      let cc = child.physical.cost()
      let sp = @plan.PhysicalPlan::PSort(input=child.physical, items=pitems, cost={
        est_rows: cc.est_rows,
        total_cost: cc.total_cost + approx_sort_cost(cc.est_rows),
      })
      { ..child, physical: sp, delivered_order: [], }
    }
    LWindow(input~, specs~, out_cols~) => {
      let child = optimize_holistic_core(
        input,
        catalog,
        stats,
        req_order=[],
        enable_pruning~,
        use_holistic~,
      )
      let pspecs : Array[@plan.PWindowSpec] = []
      for spec in specs {
        let parg : @plan.PExpr? = match spec.arg {
          Some(a) => Some(compile_pexpr_fast(a, child.schema, rec_sub))
          None => None
        }
        let ppart : Array[@plan.PExpr] = []
        for p in spec.partition_by {
          ppart.push(compile_pexpr_fast(p, child.schema, rec_sub))
        }
        let pord : Array[@plan.PSortItem] = []
        for o in spec.order_by {
          pord.push({
            expr: compile_pexpr_fast(o.expr, child.schema, rec_sub),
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
      let cc = child.physical.cost()
      let pw = @plan.PhysicalPlan::PWindow(input=child.physical, specs=pspecs, cost={
        est_rows: cc.est_rows,
        total_cost: cc.total_cost +
        cc.est_rows * (0.5 + 0.1 * specs.length().to_double()),
      })
      let (final_p, final_ord) = match
        enforce_sort_order(pw, out_cols, [], req_order, empty_eq) {
        Some(x) => x
        None => (pw, [])
      }
      {
        ..child,
        physical: final_p,
        schema: out_cols,
        delivered_order: final_ord,
      }
    }
    LAggregate(input~, group_keys~, aggs~, out_cols~) => {
      let mut all_group_cols = !group_keys.is_empty()
      let in_group_cids : Array[@plan.ColId] = []
      let out_group_cids : Array[@plan.ColId] = []
      for gk in group_keys {
        out_group_cids.push(gk.0)
        match gk.1 {
          Col(cid) => in_group_cids.push(cid)
          _ => all_group_cols = false
        }
      }

      let mut shared_arena : (
        VecArenaCtx,
        HolisticArenaInfo?,
        Int32,
        Int32,
        Int32,
        Int32,
        Int32,
      )? = None
      let mut any_leaf_ordered = false
      let child_any = match input {
        LJoin(kind=Inner | Cross, ..) => {
          let vertices : Array[@plan.LogicalPlan] = []
          let raw_conjuncts : Array[@plan.BExpr] = []
          flatten_inner_join_cluster(input, vertices, raw_conjuncts)
          if vertices.length() <= 12 {
            let leaves : Array[
              (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey]),
            ] = []
            let mut sg = 0
            let mut se = 0
            let mut st = 0
            let mut sp = 0
            for v in vertices {
              let vr = optimize_holistic_core(
                v,
                catalog,
                stats,
                req_order=[],
                enable_pruning~,
                use_holistic~,
              )
              if !vr.delivered_order.is_empty() {
                any_leaf_ordered = true
              }
              leaves.push((vr.physical, vr.schema, vr.delivered_order))
              sg += vr.memo_groups
              se += vr.memo_exprs
              st += vr.tasks_explored
              sp += vr.branches_pruned
            }
            let (ctx, info, rgid) = build_holistic_arena_ctx(
              leaves, raw_conjuncts, stats, rec_sub, enable_pruning, use_holistic,
            )
            shared_arena = Some((ctx, info, rgid, sg, se, st, sp))
            let win_any = match
              optimize_group_holistic(ctx, info, rgid, [], 1.0e30) {
              Some(w) => w
              None => raise @types.PlanError("Holistic Arena root Any failed")
            }
            {
              physical: win_any.0,
              schema: win_any.1,
              delivered_order: win_any.2,
              memo_groups: sg + ctx.groups.length(),
              memo_exprs: se + ctx.total_exprs,
              tasks_explored: st + ctx.tasks_explored,
              branches_pruned: sp + ctx.branches_pruned,
            }
          } else {
            any_leaf_ordered = true
            let cr_fb = optimize_cascades(
              input,
              catalog,
              stats,
              req_order=[],
              enable_pruning~,
            )
            { ..cr_fb, physical: mark_plan_columnar(cr_fb.physical), }
          }
        }
        _ => {
          let r0 = optimize_holistic_core(
            input,
            catalog,
            stats,
            req_order=[],
            enable_pruning~,
            use_holistic~,
          )
          any_leaf_ordered = !r0.delivered_order.is_empty() ||
            !(input is LScan(..))
          r0
        }
      }
      let cc_any = child_any.physical.cost()
      let mut est_groups = 1.0
      if !group_keys.is_empty() {
        for gk in group_keys {
          match gk.1 {
            Col(cid) =>
              match find_col_slot(child_any.schema, cid) {
                Some(si) => {
                  let cm = child_any.schema[si]
                  let ndv = match
                    lookup_table_stats_fast(stats, cm.base_table) {
                    Some(ts) =>
                      match lookup_col_stats_fast(ts, cm.base_col) {
                        Some(cs) => cs.ndv.to_double()
                        None => 10.0
                      }
                    None => 10.0
                  }
                  est_groups = est_groups * (if ndv < 1.0 { 1.0 } else { ndv })
                }
                None => est_groups = est_groups * 10.0
              }
            _ => est_groups = est_groups * 8.0
          }
        }
        if est_groups > cc_any.est_rows && cc_any.est_rows >= 1.0 {
          est_groups = cc_any.est_rows
        }
        if est_groups < 1.0 {
          est_groups = 1.0
        }
      }
      let est_rows = est_groups
      let gexprs : Array[@plan.PExpr] = []
      for gk in group_keys {
        gexprs.push(compile_pexpr_fast(gk.1, child_any.schema, rec_sub))
      }
      let paggs_any : Array[@plan.PAggSpec] = []
      for ag in aggs {
        let parg : @plan.PExpr? = match ag.arg {
          Some(a) => Some(compile_pexpr_fast(a, child_any.schema, rec_sub))
          None => None
        }
        paggs_any.push({ func: ag.func, distinct: ag.distinct, arg: parg, })
      }
      let hash_agg = @plan.PhysicalPlan::PHashAggregate(
        input=child_any.physical,
        group_exprs=gexprs,
        aggs=paggs_any,
        cost={
          est_rows,
          total_cost: cc_any.total_cost + cc_any.est_rows * 0.55,
        },
      )
      let (hash_final, hash_ord) = match
        enforce_sort_order(hash_agg, out_cols, [], req_order, empty_eq) {
        Some(x) => x
        None => (hash_agg, [])
      }

      if all_group_cols && (any_leaf_ordered || !req_order.is_empty()) {
        let mut req_covered_by_groups = !req_order.is_empty()
        if req_covered_by_groups {
          for rk in req_order {
            let mut found = false
            for og in out_group_cids {
              if og == rk.col_id {
                found = true
                break
              }
            }
            if !found {
              req_covered_by_groups = false
              break
            }
          }
        }
        let stream_req : Array[@plan.SortKey] = []
        let used_g : FixedArray[Bool] = FixedArray::make(
          in_group_cids.length(),
          false,
        )
        for rk in req_order {
          for gi in 0..<out_group_cids.length() {
            if out_group_cids[gi] == rk.col_id && !used_g[gi] {
              used_g[gi] = true
              stream_req.push({ col_id: in_group_cids[gi], asc: rk.asc, })
            }
          }
        }
        for gi in 0..<in_group_cids.length() {
          if !used_g[gi] {
            stream_req.push({ col_id: in_group_cids[gi], asc: true, })
          }
        }
        let child_ord_opt : CascadesPlanResult? = if order_satisfies(
            child_any.delivered_order,
            stream_req,
            empty_eq,
          ) {
          Some(child_any)
        } else {
          match shared_arena {
            Some((ctx, info, rgid, sg, se, st, sp)) => {
              let can_beat_hash = !use_holistic ||
                req_covered_by_groups ||
                group_may_deliver_naturally(ctx, info, rgid, stream_req)
              if !can_beat_hash {
                None
              } else {
                let hash_ub = hash_final.cost().total_cost
                let stream_local_lb = if child_any.physical.cost().est_rows >
                  0.0 {
                  child_any.physical.cost().est_rows * 0.20
                } else {
                  0.0
                }
                let child_ub = hash_ub - stream_local_lb
                if child_ub <= 0.0 ||
                  (
                    enable_pruning &&
                    ctx.groups[rgid].lower_bound_cost >= child_ub
                  ) {
                  None
                } else {
                  match
                    optimize_group_holistic(
                      ctx, info, rgid, stream_req, child_ub,
                    ) {
                    Some(w) =>
                      Some({
                        physical: w.0,
                        schema: w.1,
                        delivered_order: w.2,
                        memo_groups: sg + ctx.groups.length(),
                        memo_exprs: se + ctx.total_exprs,
                        tasks_explored: st + ctx.tasks_explored,
                        branches_pruned: sp + ctx.branches_pruned,
                      })
                    None => None
                  }
                }
              }
            }
            None =>
              if use_holistic &&
                (
                  (input is LScan(..) && !req_covered_by_groups) ||
                  in_group_cids.length() > 1
                ) {
                None
              } else {
                Some(
                  optimize_holistic_core(
                    input,
                    catalog,
                    stats,
                    req_order=stream_req,
                    enable_pruning~,
                    use_holistic~,
                  ),
                )
              }
          }
        }
        match child_ord_opt {
          Some(child_ord) => {
            let gslots : Array[Int32] = []
            let mut slots_ok = true
            for icid in in_group_cids {
              match find_col_slot(child_ord.schema, icid) {
                Some(s) => gslots.push(s)
                None => slots_ok = false
              }
            }
            if slots_ok {
              let paggs_ord : Array[@plan.PAggSpec] = []
              for ag in aggs {
                let parg : @plan.PExpr? = match ag.arg {
                  Some(a) =>
                    Some(compile_pexpr_fast(a, child_ord.schema, rec_sub))
                  None => None
                }
                paggs_ord.push({
                  func: ag.func,
                  distinct: ag.distinct,
                  arg: parg,
                })
              }
              let stream_deliv : Array[@plan.SortKey] = []
              for sk in stream_req {
                for gi in 0..<in_group_cids.length() {
                  if in_group_cids[gi] == sk.col_id {
                    stream_deliv.push({
                      col_id: out_group_cids[gi],
                      asc: sk.asc,
                    })
                    break
                  }
                }
              }
              let eff_max_groups : Int32? = if order_satisfies(
                  stream_deliv, req_order, empty_eq,
                ) {
                limit_hint
              } else {
                None
              }
              let cc_ord = child_ord.physical.cost()
              let topk_ratio = match eff_max_groups {
                Some(mg) if mg.to_double() < est_rows && est_rows > 0.0 => {
                  let r = mg.to_double() / est_rows
                  if r < 0.15 {
                    0.15
                  } else {
                    r
                  }
                }
                _ => 1.0
              }
              let eff_est = match eff_max_groups {
                Some(mg) if mg.to_double() < est_rows => mg.to_double()
                _ => est_rows
              }
              let stream_agg = @plan.PhysicalPlan::PStreamAggregate(
                input=child_ord.physical,
                group_slots=gslots,
                aggs=paggs_ord,
                max_groups=eff_max_groups,
                cost={
                  est_rows: eff_est,
                  total_cost: (cc_ord.total_cost + cc_ord.est_rows * 0.18) *
                  topk_ratio,
                },
              )
              match
                enforce_sort_order(
                  stream_agg, out_cols, stream_deliv, req_order, empty_eq,
                ) {
                Some((stream_final, s_ord)) =>
                  if stream_final.cost().total_cost <
                    hash_final.cost().total_cost {
                    return {
                      ..child_ord,
                      physical: stream_final,
                      schema: out_cols,
                      delivered_order: s_ord,
                    }
                  }
                None => ()
              }
            }
          }
          None => ()
        }
      }
      {
        ..child_any,
        physical: hash_final,
        schema: out_cols,
        delivered_order: hash_ord,
      }
    }
    LJoin(kind=Inner | Cross, ..) => {
      let vertices : Array[@plan.LogicalPlan] = []
      let raw_conjuncts : Array[@plan.BExpr] = []
      flatten_inner_join_cluster(plan, vertices, raw_conjuncts)
      if vertices.length() <= 12 {
        let leaves : Array[
          (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey]),
        ] = []
        let mut sub_g = 0
        let mut sub_e = 0
        let mut sub_t = 0
        let mut sub_p = 0
        for v in vertices {
          let vr = optimize_holistic_core(
            v,
            catalog,
            stats,
            req_order=[],
            enable_pruning~,
            use_holistic~,
          )
          leaves.push((vr.physical, vr.schema, vr.delivered_order))
          sub_g += vr.memo_groups
          sub_e += vr.memo_exprs
          sub_t += vr.tasks_explored
          sub_p += vr.branches_pruned
        }
        let (ctx, info, root_gid) = build_holistic_arena_ctx(
          leaves, raw_conjuncts, stats, rec_sub, enable_pruning, use_holistic,
        )
        let win = match
          optimize_group_holistic(ctx, info, root_gid, req_order, 1.0e30) {
          Some(w) => w
          None => raise @types.PlanError("Holistic Arena failed on root group")
        }
        {
          physical: win.0,
          schema: win.1,
          delivered_order: win.2,
          memo_groups: sub_g + ctx.groups.length(),
          memo_exprs: sub_e + ctx.total_exprs,
          tasks_explored: sub_t + ctx.tasks_explored,
          branches_pruned: sub_p + ctx.branches_pruned,
        }
      } else {
        let cr_fb = optimize_cascades(
          plan,
          catalog,
          stats,
          req_order~,
          enable_pruning~,
        )
        { ..cr_fb, physical: mark_plan_columnar(cr_fb.physical), }
      }
    }
    LJoin(left~, right~, kind~, cond~, ..) => {
      if !use_holistic {
        return optimize_cascades(
          plan,
          catalog,
          stats,
          req_order~,
          enable_pruning~,
        )
      }
      let lr_any = optimize_holistic_core(
        left,
        catalog,
        stats,
        req_order=[],
        enable_pruning~,
        use_holistic~,
      )
      let rr_any = optimize_holistic_core(
        right,
        catalog,
        stats,
        req_order=[],
        enable_pruning~,
        use_holistic~,
      )
      let (lkeys_b, rkeys_b, res_b) = extract_equi_join_keys(
        cond,
        lr_any.schema,
        rr_any.schema,
      )
      let est_rows = {
        let mut all_col_keys = res_b is None && !lkeys_b.is_empty()
        if all_col_keys {
          for ki in 0..<lkeys_b.length() {
            if !(lkeys_b[ki] is Col(_)) || !(rkeys_b[ki] is Col(_)) {
              all_col_keys = false
              break
            }
          }
        }
        if all_col_keys {
          let lr = {
            let v = lr_any.physical.cost().est_rows
            if v < 0.0 {
              0.0
            } else {
              v
            }
          }
          let rr = {
            let v = rr_any.physical.cost().est_rows
            if v < 0.0 {
              0.0
            } else {
              v
            }
          }
          let mut eq_sel = 1.0
          let mut eff_ndv_r = 1.0
          for ki in 0..<lkeys_b.length() {
            let base_l = match lkeys_b[ki] {
              Col(cid) =>
                match find_col_slot(lr_any.schema, cid) {
                  Some(si) => {
                    let cm = lr_any.schema[si]
                    match lookup_table_stats_fast(stats, cm.base_table) {
                      Some(ts) =>
                        match lookup_col_stats_fast(ts, cm.base_col) {
                          Some(cs) => {
                            let d = cs.ndv.to_double()
                            if d < 1.0 {
                              1.0
                            } else {
                              d
                            }
                          }
                          None => 10.0
                        }
                      None => 10.0
                    }
                  }
                  None => 10.0
                }
              _ => 10.0
            }
            let base_r = match rkeys_b[ki] {
              Col(cid) =>
                match find_col_slot(rr_any.schema, cid) {
                  Some(si) => {
                    let cm = rr_any.schema[si]
                    match lookup_table_stats_fast(stats, cm.base_table) {
                      Some(ts) =>
                        match lookup_col_stats_fast(ts, cm.base_col) {
                          Some(cs) => {
                            let d = cs.ndv.to_double()
                            if d < 1.0 {
                              1.0
                            } else {
                              d
                            }
                          }
                          None => 10.0
                        }
                      None => 10.0
                    }
                  }
                  None => 10.0
                }
              _ => 10.0
            }
            let domain_ndv = if base_l > base_r { base_l } else { base_r }
            let d = if domain_ndv < 1.0 { 1.0 } else { domain_ndv }
            eq_sel *= 1.0 / d
            eff_ndv_r *= if rr < base_r { rr } else { base_r }
          }
          let inner_rows = lr * rr * eq_sel
          let est = match kind {
            Inner => inner_rows
            Left => if inner_rows < lr { lr } else { inner_rows }
            Right => if inner_rows < rr { rr } else { inner_rows }
            Full => if inner_rows < lr + rr { lr + rr } else { inner_rows }
            Semi =>
              if rr <= 0.0 {
                0.0
              } else {
                let raw_p = (if eff_ndv_r < 0.5 { 0.5 } else { eff_ndv_r }) *
                  eq_sel
                let p = if raw_p < 0.0 {
                  0.0
                } else if raw_p > 1.0 {
                  1.0
                } else {
                  raw_p
                }
                lr * p
              }
            Anti => {
              let raw_p = (if eff_ndv_r < 0.5 { 0.5 } else { eff_ndv_r }) *
                eq_sel
              let mp = if raw_p < 0.0 {
                0.0
              } else if raw_p > 1.0 {
                1.0
              } else {
                raw_p
              }
              let keep = 1.0 - mp
              lr * (if keep < 0.0 { 0.0 } else { keep })
            }
            Cross => lr * rr
          }
          if est < 0.5 && lr > 0.0 && (kind != Semi || rr > 0.0) {
            0.5
          } else {
            est
          }
        } else {
          let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
          for c in lr_any.schema {
            schema_map[c.col_id] = c
          }
          for c in rr_any.schema {
            schema_map[c.col_id] = c
          }
          @stats.estimate_join_cardinality(
            lr_any.physical.cost().est_rows,
            rr_any.physical.cost().est_rows,
            lkeys_b,
            rkeys_b,
            res_b,
            kind,
            stats,
            schema_map,
          )
        }
      }
      let hj = build_hash_or_nl_join_keys(
        lr_any.physical,
        rr_any.physical,
        lr_any.schema,
        rr_any.schema,
        kind,
        cond,
        Some(est_rows),
        rec_sub,
        true,
        lkeys_b,
        rkeys_b,
        res_b,
      )
      let out_sch : Array[@plan.ColMeta] = if kind == Semi || kind == Anti {
        lr_any.schema
      } else {
        combine_join_schemas_kind(lr_any.schema, rr_any.schema, kind)
      }
      let lr_delivered = if kind == Right || kind == Full {
        []
      } else {
        lr_any.delivered_order
      }
      let (best_hj, best_hj_ord) = match
        enforce_sort_order(hj, out_sch, lr_delivered, req_order, empty_eq) {
        Some(x) => x
        None => (hj, lr_delivered)
      }

      let (lk_cols, rk_cols, pure_equi) = extract_pure_col_keys(
        lkeys_b, rkeys_b,
      )
      if pure_equi && !lk_cols.is_empty() && kind != Right && kind != Full {
        let req_l : Array[@plan.SortKey] = []
        let req_r : Array[@plan.SortKey] = []
        let key_asc : Array[Bool] = []
        for k in 0..<lk_cols.length() {
          req_l.push({ col_id: lk_cols[k], asc: true, })
          req_r.push({ col_id: rk_cols[k], asc: true, })
          key_asc.push(true)
        }
        let l_sat = order_satisfies(lr_any.delivered_order, req_l, empty_eq)
        let r_sat = order_satisfies(rr_any.delivered_order, req_r, empty_eq)
        let l_extra = if !l_sat && left is LScan(..) {
          approx_sort_cost(lr_any.physical.cost().est_rows)
        } else {
          0.0
        }
        let r_extra = if !r_sat && right is LScan(..) {
          approx_sort_cost(rr_any.physical.cost().est_rows)
        } else {
          0.0
        }
        let min_mj = lr_any.physical.cost().total_cost +
          l_extra +
          rr_any.physical.cost().total_cost +
          r_extra +
          (lr_any.physical.cost().est_rows + rr_any.physical.cost().est_rows) *
          0.42 +
          est_rows * 0.10
        if !enable_pruning || min_mj < best_hj.cost().total_cost {
          let lr_ord = if l_sat {
            lr_any
          } else {
            optimize_holistic_core(
              left,
              catalog,
              stats,
              req_order=req_l,
              enable_pruning~,
              use_holistic~,
            )
          }
          let rr_ord = if r_sat {
            rr_any
          } else {
            optimize_holistic_core(
              right,
              catalog,
              stats,
              req_order=req_r,
              enable_pruning~,
              use_holistic~,
            )
          }
          let lslots : Array[Int32] = []
          let rslots : Array[Int32] = []
          let mut ok_slots = true
          for k in 0..<lk_cols.length() {
            match
              (
                find_col_slot(lr_ord.schema, lk_cols[k]),
                find_col_slot(rr_ord.schema, rk_cols[k]),
              ) {
              (Some(ls), Some(rs)) => {
                lslots.push(ls)
                rslots.push(rs)
              }
              _ => ok_slots = false
            }
          }
          if ok_slots {
            let res_p : @plan.PExpr? = match res_b {
              Some(rb) => {
                let full_comb : Array[@plan.ColMeta] = []
                for c in lr_ord.schema {
                  full_comb.push(c)
                }
                for c in rr_ord.schema {
                  full_comb.push(c)
                }
                Some(@plan.compile_pexpr(rb, full_comb, rec_sub))
              }
              None => None
            }
            let merge_local = (
                lr_ord.physical.cost().est_rows +
                rr_ord.physical.cost().est_rows
              ) *
              0.42 +
              est_rows * 0.10
            let res_cpu = match res_p {
              Some(_) => est_rows * 0.25
              None => 0.0
            }
            let mj = @plan.PhysicalPlan::PMergeJoin(
              left=lr_ord.physical,
              right=rr_ord.physical,
              kind~,
              left_keys=lslots,
              right_keys=rslots,
              key_asc~,
              left_arity=lr_ord.schema.length(),
              right_arity=rr_ord.schema.length(),
              residual=res_p,
              cost={
                est_rows,
                total_cost: lr_ord.physical.cost().total_cost +
                rr_ord.physical.cost().total_cost +
                merge_local +
                res_cpu,
              },
            )
            let mj_out_sch : Array[@plan.ColMeta] = if kind == Semi ||
              kind == Anti {
              lr_ord.schema
            } else {
              combine_join_schemas_kind(lr_ord.schema, rr_ord.schema, kind)
            }
            match
              enforce_sort_order(
                mj,
                mj_out_sch,
                lr_ord.delivered_order,
                req_order,
                empty_eq,
              ) {
              Some((mj_final, mj_ord)) =>
                if mj_final.cost().total_cost < best_hj.cost().total_cost {
                  return {
                    physical: mj_final,
                    schema: mj_out_sch,
                    delivered_order: mj_ord,
                    memo_groups: lr_ord.memo_groups + rr_ord.memo_groups + 1,
                    memo_exprs: lr_ord.memo_exprs + rr_ord.memo_exprs + 2,
                    tasks_explored: lr_ord.tasks_explored +
                    rr_ord.tasks_explored +
                    1,
                    branches_pruned: lr_ord.branches_pruned +
                    rr_ord.branches_pruned,
                  }
                }
              None => ()
            }
          }
        }
      }
      {
        physical: best_hj,
        schema: out_sch,
        delivered_order: best_hj_ord,
        memo_groups: lr_any.memo_groups + rr_any.memo_groups + 1,
        memo_exprs: lr_any.memo_exprs + rr_any.memo_exprs + 1,
        tasks_explored: lr_any.tasks_explored + rr_any.tasks_explored + 1,
        branches_pruned: lr_any.branches_pruned + rr_any.branches_pruned + 1,
      }
    }
    LDistinct(input~, ..) => {
      let child = optimize_holistic_core(
        input,
        catalog,
        stats,
        req_order=[],
        enable_pruning~,
        use_holistic~,
      )
      let cc = child.physical.cost()
      let dp = @plan.PhysicalPlan::PDistinct(
        input=child.physical,
        arity=child.schema.length(),
        cost={
          est_rows: if cc.est_rows * 0.5 < 1.0 {
            1.0
          } else {
            cc.est_rows * 0.5
          },
          total_cost: cc.total_cost + cc.est_rows * 0.4,
        },
      )
      let (final_p, final_ord) = match
        enforce_sort_order(dp, child.schema, [], req_order, empty_eq) {
        Some(x) => x
        None => (dp, [])
      }
      { ..child, physical: final_p, delivered_order: final_ord, }
    }
    LLimit(input~, limit~, offset~, ..) => {
      let eff_lim = match limit {
        Some(lim) => if lim < 0 { 0 } else { lim }
        None => 0
      }
      let eff_off = if offset < 0 { 0 } else { offset }
      let sub_limit : Int32? = match limit {
        Some(_) =>
          Some(
            if eff_lim > 2147483647 - eff_off {
              2147483647
            } else {
              eff_lim + eff_off
            },
          )
        None => None
      }
      let child = optimize_holistic_core(
        input,
        catalog,
        stats,
        req_order=[],
        limit_hint=sub_limit,
        enable_pruning~,
        use_holistic~,
      )
      let cc = child.physical.cost()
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
      let lp = @plan.PhysicalPlan::PLimit(
        input=child.physical,
        limit~,
        offset~,
        cost={ est_rows, total_cost: cc.total_cost, },
      )
      let (final_p, final_ord) = match
        enforce_sort_order(lp, child.schema, [], req_order, empty_eq) {
        Some(x) => x
        None => (lp, [])
      }
      { ..child, physical: final_p, delivered_order: final_ord, }
    }
    LSetOp(first~, ops~, out_cols~) => {
      let f = optimize_holistic_core(
        first,
        catalog,
        stats,
        req_order=[],
        enable_pruning~,
        use_holistic~,
      )
      let bphys : Array[(@sql.SetOpKind, @plan.PhysicalPlan)] = []
      let mut total_cost = f.physical.cost().total_cost
      let mut est_rows = f.physical.cost().est_rows
      let mut memo_groups = f.memo_groups
      let mut memo_exprs = f.memo_exprs
      let mut tasks_explored = f.tasks_explored
      let mut branches_pruned = f.branches_pruned
      for pair in ops {
        let b = optimize_holistic_core(
          pair.1,
          catalog,
          stats,
          req_order=[],
          enable_pruning~,
          use_holistic~,
        )
        total_cost += b.physical.cost().total_cost
        est_rows += b.physical.cost().est_rows
        memo_groups += b.memo_groups
        memo_exprs += b.memo_exprs
        tasks_explored += b.tasks_explored
        branches_pruned += b.branches_pruned
        bphys.push((pair.0, b.physical))
      }
      let sp = @plan.PhysicalPlan::PSetOp(
        first=f.physical,
        ops=bphys,
        arity=out_cols.length(),
        cost={ est_rows, total_cost, },
      )
      let (final_p, final_ord) = match
        enforce_sort_order(sp, out_cols, [], req_order, empty_eq) {
        Some(x) => x
        None => (sp, [])
      }
      {
        physical: final_p,
        schema: out_cols,
        delivered_order: final_ord,
        memo_groups,
        memo_exprs,
        tasks_explored,
        branches_pruned,
      }
    }
  }
}
