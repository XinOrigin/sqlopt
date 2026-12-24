///|
/// Round 4 (`O4_Cascades`): Columbia/Cascades Top-Down Memo Optimizer
/// - Explicit `Memo` with Equivalence `MemoGroup`s, multi-orientation `MemoExpr`s,
///   and Shapiro-sound `(OrderSpec, Winner / FailedUpperBound)` caching
/// - Physical Property Propagation (`OrderSpec`):
///   - Clustered Ascending `RangeScan` ($O(\log N)$ binary search + absorbed range elision)
///   - Zero-Sort `PMergeJoin` (`Inner`, `Left`, `Semi`, `Anti`) vs `PHashJoin`
///   - Zero-Hash `PStreamAggregate` vs `PHashAggregate`
///   - Automatic `PSort` Property Enforcer & Redundant `ORDER BY` Sort Elision
/// - Admissible Lower-Bound & Upper-Bound Branch-and-Bound Search Pruning

///|
#derive(@debug.Debug)
pub(all) struct CascadesPlanResult {
  physical : @plan.PhysicalPlan
  schema : Array[@plan.ColMeta]
  delivered_order : Array[@plan.SortKey]
  memo_groups : Int32
  memo_exprs : Int32
  tasks_explored : Int32
  branches_pruned : Int32
}

///|
fn verified_join_prune(
  lb_l : Double,
  lb_r : Double,
  min_loc : Double,
  best_ub : Double,
) -> Bool {
  if lb_l < 0.0 || lb_r < 0.0 || min_loc < 0.0 {
    return false
  }
  if best_ub >= 7000000.0 {
    return lb_l + lb_r + min_loc >= best_ub
  }
  let l_i = (lb_l * 64.0).to_int()
  let r_i = (lb_r * 64.0).to_int()
  let m_i = (min_loc * 64.0).to_int()
  let ub_i = if best_ub <= 0.0 { 0 } else { (best_ub * 64.0).ceil().to_int() }
  @verified.cascades_prune_is_sound(l_i, r_i, m_i, ub_i)
}

///|
fn verified_sort_prune(
  lb_grp : Double,
  min_sort : Double,
  best_ub : Double,
) -> Bool {
  if lb_grp < 0.0 || min_sort < 0.0 {
    return false
  }
  if best_ub >= 15000000.0 {
    return lb_grp + min_sort >= best_ub
  }
  let g_i = (lb_grp * 64.0).to_int()
  let s_i = (min_sort * 64.0).to_int()
  let ub_i = if best_ub <= 0.0 { 0 } else { (best_ub * 64.0).ceil().to_int() }
  @verified.order_sort_prune_is_sound(g_i, s_i, ub_i)
}

///|
fn col_in_same_eq_class(
  a : @plan.ColId,
  b : @plan.ColId,
  eq_pairs : Array[(@plan.ColId, @plan.ColId)],
) -> Bool {
  if a == b {
    return true
  }
  if eq_pairs.is_empty() {
    return false
  }
  // Small BFS over `eq_pairs`
  let visited : Map[@plan.ColId, Bool] = Map([])
  let queue : Array[@plan.ColId] = [a]
  visited[a] = true
  let mut qi = 0
  while qi < queue.length() {
    let cur = queue[qi]
    qi += 1
    for ep in eq_pairs {
      let nxt : @plan.ColId? = if ep.0 == cur {
        Some(ep.1)
      } else if ep.1 == cur {
        Some(ep.0)
      } else {
        None
      }
      match nxt {
        Some(v) => {
          if v == b {
            return true
          }
          if !visited.contains(v) {
            visited[v] = true
            queue.push(v)
          }
        }
        None => ()
      }
    }
  }
  false
}

///|
/// Return `true` if physical stream order `delivered` satisfies `required`
/// modulo verified non-null equi-join column equivalences `eq_pairs`.
pub fn order_satisfies(
  delivered : Array[@plan.SortKey],
  required : Array[@plan.SortKey],
  eq_pairs : Array[(@plan.ColId, @plan.ColId)],
) -> Bool {
  if required.is_empty() {
    return true
  }
  if delivered.length() < required.length() {
    return false
  }
  for i in 0..<required.length() {
    if delivered[i].asc != required[i].asc ||
      !col_in_same_eq_class(delivered[i].col_id, required[i].col_id, eq_pairs) {
      return false
    }
  }
  true
}

///|
fn order_spec_eq(a : Array[@plan.SortKey], b : Array[@plan.SortKey]) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i in 0..<a.length() {
    if a[i] != b[i] {
      return false
    }
  }
  true
}

///|
fn approx_sort_cost(rows : Double) -> Double {
  let n = if rows < 2.0 { 2.0 } else { rows }
  let mut log_n = 1.0
  let mut tmp = n
  while tmp > 2.0 {
    tmp *= 0.5
    log_n += 1.0
  }
  n * log_n * 0.5
}

///|
fn find_col_slot(schema : Array[@plan.ColMeta], cid : @plan.ColId) -> Int32? {
  for i in 0..<schema.length() {
    if schema[i].col_id == cid {
      return Some(i)
    }
  }
  None
}

///|
fn enforce_sort_order(
  phys : @plan.PhysicalPlan,
  schema : Array[@plan.ColMeta],
  delivered : Array[@plan.SortKey],
  required : Array[@plan.SortKey],
  eq_pairs : Array[(@plan.ColId, @plan.ColId)],
) -> (@plan.PhysicalPlan, Array[@plan.SortKey])? {
  if order_satisfies(delivered, required, eq_pairs) {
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
fn tighten_lower_bound(
  cur : (@types.Value, Bool)?,
  cand_v : @types.Value,
  cand_inc : Bool,
) -> (@types.Value, Bool)? {
  match cur {
    None => Some((cand_v, cand_inc))
    Some((cv, cinc)) =>
      match @types.sql_compare(cand_v, cv) {
        Some(c) =>
          if c > 0 {
            Some((cand_v, cand_inc))
          } else if c < 0 {
            Some((cv, cinc))
          } else {
            Some((cv, cinc && cand_inc))
          }
        None => Some((cv, cinc))
      }
  }
}

///|
fn tighten_upper_bound(
  cur : (@types.Value, Bool)?,
  cand_v : @types.Value,
  cand_inc : Bool,
) -> (@types.Value, Bool)? {
  match cur {
    None => Some((cand_v, cand_inc))
    Some((cv, cinc)) =>
      match @types.sql_compare(cand_v, cv) {
        Some(c) =>
          if c < 0 {
            Some((cand_v, cand_inc))
          } else if c > 0 {
            Some((cv, cinc))
          } else {
            Some((cv, cinc && cand_inc))
          }
        None => Some((cv, cinc))
      }
  }
}

///|
/// Lower `LScan` in `O4_Cascades`, extracting verified clustered-column binary-search
/// bounds (`ClusteredScanRange`), stripping absorbed clustered range predicates, and
/// advertising natural physical `OrderSpec`.
fn lower_cascades_scan(
  table_name : String,
  table_alias : String,
  pushed_preds : Array[@plan.BExpr],
  out_cols : Array[@plan.ColMeta],
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  rec_sub : (@plan.LogicalPlan) -> @plan.PhysicalPlan raise @types.SqlOptError,
) -> (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey]) raise @types.SqlOptError {
  let tbl = match catalog.get_table(table_name) {
    Some(t) => t
    None => raise @types.PlanError("Unknown table in scan: " + table_name)
  }
  let col_indices : Array[Int32] = []
  let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
  for c in out_cols {
    schema_map[c.col_id] = c
    match tbl.find_column(c.base_col) {
      Some(idx) => col_indices.push(idx)
      None =>
        raise @types.PlanError(
          "Column not found in table " + table_name + ": " + c.base_col,
        )
    }
  }
  let ordered_preds = @stats.order_preds_by_selectivity(
    pushed_preds, stats, schema_map,
  )

  // Detect verified clustered ascending column (`ts.row_count == tbl.row_count()`)
  let mut clustered_base_idx = -1
  let mut clustered_col_name = ""
  let mut clustered_sample : @types.Value? = None
  match stats.tables.get(table_name.to_lower()) {
    Some(ts) if ts.row_count == tbl.row_count() && ts.row_count > 0 =>
      for c_idx in 0..<tbl.columns.length() {
        let cname = tbl.columns[c_idx].name.to_lower()
        match ts.columns.get(cname) {
          Some(cs) if cs.is_sorted_asc && cs.null_count == 0 => {
            clustered_base_idx = c_idx
            clustered_col_name = cname
            clustered_sample = cs.min_val
            break
          }
          _ => ()
        }
      }
    _ => ()
  }

  let delivered : Array[@plan.SortKey] = []
  let mut scan_range : @plan.ClusteredScanRange? = None
  let residual_preds : Array[@plan.BExpr] = []

  if clustered_base_idx >= 0 {
    let mut clust_cid_opt : @plan.ColId? = None
    for c in out_cols {
      if c.base_col == clustered_col_name {
        clust_cid_opt = Some(c.col_id)
        delivered.push({ col_id: c.col_id, asc: true, })
        break
      }
    }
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
      }
    }
    scan_range = Some({ base_col: clustered_base_idx, lo: lo_b, hi: hi_b, })
  } else {
    for p in ordered_preds {
      residual_preds.push(p)
    }
  }

  let ppreds : Array[@plan.PExpr] = []
  for p in residual_preds {
    ppreds.push(@plan.compile_pexpr(p, out_cols, rec_sub))
  }
  let base_cost = @stats.cbo_scan_cost(
    catalog, stats, table_name, out_cols, ordered_preds,
  )
  let final_cost : @plan.PlanCost = match scan_range {
    Some(sr) if sr.lo is Some(_) || sr.hi is Some(_) => {
      // Estimate fraction of rows touched inside `[lo, hi]` via histogram!
      let range_only : Array[@plan.BExpr] = []
      for p in ordered_preds {
        let mut in_res = false
        for rp in residual_preds {
          if @plan.bexpr_eq(p, rp) {
            in_res = true
            break
          }
        }
        if !in_res {
          range_only.push(p)
        }
      }
      let nrows = stats.table_row_count(catalog, table_name)
      let rsel = @stats.estimate_conjuncts_selectivity(
        range_only, stats, schema_map,
      )
      let touched = if nrows * rsel < 1.0 { 1.0 } else { nrows * rsel }
      let width_cost = 0.02 * out_cols.length().to_double()
      {
        est_rows: base_cost.est_rows,
        total_cost: 3.0 +
        touched * (0.8 + width_cost + 0.15 * ppreds.length().to_double()),
      }
    }
    _ => base_cost
  }
  (
    PSeqScan(
      table_name~,
      table_alias~,
      col_indices~,
      pushed_preds=ppreds,
      scan_range~,
      use_columnar=false,
      cost=final_cost,
    ),
    out_cols,
    delivered,
  )
}

///|
priv enum MemoExpr {
  LeafScan(
    phys~ : @plan.PhysicalPlan,
    schema~ : Array[@plan.ColMeta],
    order~ : Array[@plan.SortKey],
  )
  InnerJoinExpr(
    left_gid~ : Int32,
    right_gid~ : Int32,
    cond~ : @plan.BExpr?,
    lkeys_col~ : Array[@plan.ColId],
    rkeys_col~ : Array[@plan.ColId],
    is_pure_col_equi~ : Bool,
  )
}

///|
priv struct WinnerEntry {
  req_order : Array[@plan.SortKey]
  mut solved : (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey])?
  mut failed_bound : Double
}

///|
priv struct MemoGroup {
  rel_set : @plan.RelSet
  mut est_rows : Double
  mut lower_bound_cost : Double
  exprs : Array[MemoExpr]
  eq_pairs : Array[(@plan.ColId, @plan.ColId)]
  winners : Array[WinnerEntry]
}

///|
priv struct CascadesMemoCtx {
  groups : Array[MemoGroup]
  rel_to_gid : Map[@plan.RelSet, Int32]
  col_to_v : Map[@plan.ColId, Int32]
  rec_sub : (@plan.LogicalPlan) -> @plan.PhysicalPlan raise @types.SqlOptError
  enable_pruning : Bool
  mut total_exprs : Int32
  mut tasks_explored : Int32
  mut branches_pruned : Int32
}

///|
fn min_join_local_cost(est_l : Double, est_r : Double) -> Double {
  (est_l + est_r) * 0.20
}

///|
fn CascadesMemoCtx::get_or_create_group(
  self : CascadesMemoCtx,
  rs : @plan.RelSet,
  eq_pairs : Array[(@plan.ColId, @plan.ColId)],
) -> Int32 {
  match self.rel_to_gid.get(rs) {
    Some(gid) => gid
    None => {
      let gid = self.groups.length()
      self.groups.push({
        rel_set: rs,
        est_rows: 1.0,
        lower_bound_cost: 0.0,
        exprs: [],
        eq_pairs,
        winners: [],
      })
      self.rel_to_gid[rs] = gid
      gid
    }
  }
}

///|
fn extract_pure_col_keys(
  lkeys : Array[@plan.BExpr],
  rkeys : Array[@plan.BExpr],
) -> (Array[@plan.ColId], Array[@plan.ColId], Bool) {
  let n = lkeys.length()
  if n == 0 {
    return ([], [], false)
  }
  for i in 0..<n {
    match (lkeys[i], rkeys[i]) {
      (Col(_), Col(_)) => ()
      _ => return ([], [], false)
    }
  }
  let lc : Array[@plan.ColId] = Array(capacity=n)
  let rc : Array[@plan.ColId] = Array(capacity=n)
  for i in 0..<n {
    match (lkeys[i], rkeys[i]) {
      (Col(a), Col(b)) => {
        lc.push(a)
        rc.push(b)
      }
      _ => ()
    }
  }
  (lc, rc, true)
}

///|
/// Top-down Cascades optimization of equivalence group `gid` under required `req_order`
/// and upper cost limit `cost_limit`.
fn CascadesMemoCtx::optimize_group(
  self : CascadesMemoCtx,
  gid : Int32,
  req_order : Array[@plan.SortKey],
  cost_limit : Double,
) -> (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey])? raise @types.SqlOptError {
  let grp = self.groups[gid]
  if self.enable_pruning && grp.lower_bound_cost >= cost_limit {
    self.branches_pruned += 1
    return None
  }

  // Check Memo Winner / Failed-Bound Cache
  let mut cache_idx = -1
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
          if self.enable_pruning && cost_limit <= grp.winners[i].failed_bound {
            self.branches_pruned += 1
            return None
          }
      }
      break
    }
  }
  if cache_idx < 0 {
    cache_idx = grp.winners.length()
    grp.winners.push({
      req_order: req_order.copy(),
      solved: None,
      failed_bound: -1.0,
    })
  }

  self.tasks_explored += 1
  let mut best_cost = cost_limit
  let mut best_win : (
    @plan.PhysicalPlan,
    Array[@plan.ColMeta],
    Array[@plan.SortKey],
  )? = None

  // Rank expressions by optimistic lower bound so tight upper bounds are found immediately!
  let order_indices : Array[(Double, Int32)] = []
  for idx in 0..<grp.exprs.length() {
    let score = match grp.exprs[idx] {
      LeafScan(phys~, ..) => phys.cost().total_cost
      InnerJoinExpr(left_gid~, right_gid~, ..) => {
        let lg = self.groups[left_gid]
        let rg = self.groups[right_gid]
        lg.lower_bound_cost +
        rg.lower_bound_cost +
        (lg.est_rows + rg.est_rows) * 0.6
      }
    }
    order_indices.push((score, idx))
  }
  order_indices.sort_by((a, b) => {
    if a.0 < b.0 {
      -1
    } else if a.0 > b.0 {
      1
    } else {
      0
    }
  })

  for item in order_indices {
    let expr = grp.exprs[item.1]
    match expr {
      LeafScan(phys~, schema~, order~) =>
        match enforce_sort_order(phys, schema, order, req_order, grp.eq_pairs) {
          Some((enforced_p, deliv)) =>
            if enforced_p.cost().total_cost < best_cost {
              best_cost = enforced_p.cost().total_cost
              best_win = Some((enforced_p, schema, deliv))
            }
          None => ()
        }
      InnerJoinExpr(
        left_gid~,
        right_gid~,
        cond~,
        lkeys_col~,
        rkeys_col~,
        is_pure_col_equi~,
      ) => {
        let lg = self.groups[left_gid]
        let rg = self.groups[right_gid]
        let min_loc = min_join_local_cost(lg.est_rows, rg.est_rows)
        if self.enable_pruning &&
          verified_join_prune(
            lg.lower_bound_cost,
            rg.lower_bound_cost,
            min_loc,
            best_cost,
          ) {
          self.branches_pruned += 1
          continue
        }

        // Implementation Rule 1: `ImplHashJoin` (building on smaller `left_gid`, streaming `right_gid`!)
        // Only canonical orientation `est(left_gid) <= est(right_gid)` or order-preserving probe is needed!
        if lg.est_rows <= rg.est_rows * 1.25 || !req_order.is_empty() {
          let budget_l = best_cost - rg.lower_bound_cost - min_loc
          match self.optimize_group(left_gid, [], budget_l) {
            Some((lp, lsch, l_ord)) => {
              let mut right_covers_req = !req_order.is_empty() &&
                lp.cost().est_rows < rg.est_rows
              if right_covers_req {
                for rk in req_order {
                  match self.col_to_v.get(rk.col_id) {
                    Some(vi) if rg.rel_set.contains_rel(vi) => ()
                    _ => right_covers_req = false
                  }
                }
              }
              let req_r_hj = if right_covers_req { req_order } else { [] }
              let budget_r = best_cost - lp.cost().total_cost - min_loc
              if !self.enable_pruning || rg.lower_bound_cost < budget_r {
                match self.optimize_group(right_gid, req_r_hj, budget_r) {
                  Some((rp, rsch, r_ord)) => {
                    let jkind : @sql.JoinKind = if cond is None {
                      Cross
                    } else {
                      Inner
                    }
                    let cand = build_hash_or_nl_join(
                      lp,
                      rp,
                      lsch,
                      rsch,
                      jkind,
                      cond,
                      Some(grp.est_rows),
                      self.rec_sub,
                      allow_cbo=true,
                    )
                    let comb_sch : Array[@plan.ColMeta] = []
                    for c in lsch {
                      comb_sch.push(c)
                    }
                    for c in rsch {
                      comb_sch.push(c)
                    }
                    // Determine preserved physical order from streaming probe side!
                    let deliv_hj = match cand {
                      PHashJoin(build_left=true, ..) => r_ord
                      PHashJoin(build_left=false, ..) => l_ord
                      _ => l_ord
                    }
                    match
                      enforce_sort_order(
                        cand,
                        comb_sch,
                        deliv_hj,
                        req_order,
                        grp.eq_pairs,
                      ) {
                      Some((enforced_p, final_ord)) =>
                        if enforced_p.cost().total_cost < best_cost {
                          best_cost = enforced_p.cost().total_cost
                          best_win = Some((enforced_p, comb_sch, final_ord))
                        }
                      None => ()
                    }
                  }
                  None => ()
                }
              } else {
                self.branches_pruned += 1
              }
            }
            None => ()
          }
        }

        // Implementation Rule 2: `ImplMergeJoin` (Zero-Hash Streaming Equi-Join!)
        if is_pure_col_equi && lkeys_col.length() > 0 {
          let merge_local = (lg.est_rows + rg.est_rows) * 0.42 +
            grp.est_rows * 0.10
          if self.enable_pruning &&
            verified_join_prune(
              lg.lower_bound_cost,
              rg.lower_bound_cost,
              merge_local,
              best_cost,
            ) {
            self.branches_pruned += 1
          } else {
            let lead_asc = if !req_order.is_empty() &&
              col_in_same_eq_class(
                req_order[0].col_id,
                lkeys_col[0],
                grp.eq_pairs,
              ) {
              req_order[0].asc
            } else {
              true
            }
            let req_l : Array[@plan.SortKey] = []
            let req_r : Array[@plan.SortKey] = []
            let key_asc : Array[Bool] = []
            for k in 0..<lkeys_col.length() {
              let asc = if k == 0 { lead_asc } else { true }
              req_l.push({ col_id: lkeys_col[k], asc, })
              req_r.push({ col_id: rkeys_col[k], asc, })
              key_asc.push(asc)
            }
            let budget_l = best_cost - rg.lower_bound_cost - merge_local
            match self.optimize_group(left_gid, req_l, budget_l) {
              Some((lp, lsch, l_ord)) => {
                let budget_r = best_cost - lp.cost().total_cost - merge_local
                match self.optimize_group(right_gid, req_r, budget_r) {
                  Some((rp, rsch, _)) => {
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
                      let (_, _, res_b) = extract_equi_join_keys(
                        cond, lsch, rsch,
                      )
                      let comb_sch : Array[@plan.ColMeta] = []
                      for c in lsch {
                        comb_sch.push(c)
                      }
                      for c in rsch {
                        comb_sch.push(c)
                      }
                      let res_p : @plan.PExpr? = match res_b {
                        Some(rb) =>
                          Some(@plan.compile_pexpr(rb, comb_sch, self.rec_sub))
                        None => None
                      }
                      let res_cpu = match res_p {
                        Some(_) => grp.est_rows * 0.25
                        None => 0.0
                      }
                      let mj_cost : @plan.PlanCost = {
                        est_rows: grp.est_rows,
                        total_cost: lp.cost().total_cost +
                        rp.cost().total_cost +
                        merge_local +
                        res_cpu,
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
                        cost=mj_cost,
                      )
                      match
                        enforce_sort_order(
                          mj,
                          comb_sch,
                          l_ord,
                          req_order,
                          grp.eq_pairs,
                        ) {
                        Some((enforced_p, final_ord)) =>
                          if enforced_p.cost().total_cost < best_cost {
                            best_cost = enforced_p.cost().total_cost
                            best_win = Some((enforced_p, comb_sch, final_ord))
                          }
                        None => ()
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
fn build_cascades_memo_ctx(
  leaves : Array[
    (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey]),
  ],
  raw_conjuncts : Array[@plan.BExpr],
  stats : @stats.StatsCatalog,
  rec_sub : (@plan.LogicalPlan) -> @plan.PhysicalPlan raise @types.SqlOptError,
  enable_pruning : Bool,
) -> (CascadesMemoCtx, Int32) raise @types.SqlOptError {
  let k = leaves.length()
  let col_to_v : Map[@plan.ColId, Int32] = Map([])
  let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
  for i in 0..<k {
    for c in leaves[i].1 {
      col_to_v[c.col_id] = i
      schema_map[c.col_id] = c
    }
  }
  let closed = infer_transitive_predicates(raw_conjuncts)
  let eq_pairs : Array[(@plan.ColId, @plan.ColId)] = []
  let preds : Array[JoinPredicate] = []
  let edges : Array[HyperEdge] = []
  let leaf_extra : Array[Array[@plan.BExpr]] = Array::makei(leaves.length(), fn(
    _,
  ) {
    []
  })

  for p in closed {
    match p {
      Binary(op=Eq, Col(a), Col(b)) if a != b => eq_pairs.push((a, b))
      _ => ()
    }
    let cols : Map[@plan.ColId, Bool] = Map([])
    @plan.collect_col_ids(p, cols)
    let mut rmask = @plan.RelSet::empty()
    for cid, _ in cols {
      match col_to_v.get(cid) {
        Some(vi) => rmask = rmask.union(@plan.RelSet::singleton(vi))
        None => ()
      }
    }
    let deg = rmask.count()
    if deg == 0 {
      leaf_extra[0].push(p)
    } else if deg == 1 {
      let vi = lowest_rel_idx(rmask)
      leaf_extra[vi].push(p)
    } else if deg >= 2 {
      preds.push({ rel_mask: rmask, expr: p, })
      let elems = relset_elements_asc(rmask)
      if deg == 2 {
        edges.push({
          u_set: @plan.RelSet::singleton(elems[0]),
          v_set: @plan.RelSet::singleton(elems[1]),
        })
      } else {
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
            edges.push({ u_set, v_set, })
          }
        }
      }
    }
  }
  for vi in 0..<leaves.length() {
    if !leaf_extra[vi].is_empty() {
      let (lp, lsch, lord) = leaves[vi]
      let comb = @plan.combine_conjuncts(leaf_extra[vi])
      let ppred = @plan.compile_pexpr(comb, lsch, rec_sub)
      let cc = lp.cost()
      let fp = @plan.PhysicalPlan::PFilter(input=lp, pred=ppred, cost={
        est_rows: cc.est_rows * 0.5,
        total_cost: cc.total_cost + cc.est_rows * 0.2,
      })
      leaves[vi] = (fp, lsch, lord)
    }
  }

  let ctx : CascadesMemoCtx = {
    groups: [],
    rel_to_gid: Map([]),
    col_to_v,
    rec_sub,
    enable_pruning,
    total_exprs: 0,
    tasks_explored: 0,
    branches_pruned: 0,
  }

  let group_rep_schema : Map[@plan.RelSet, Array[@plan.ColMeta]] = Map([])
  for i in 0..<k {
    let rs = @plan.RelSet::singleton(i)
    let gid = ctx.get_or_create_group(rs, eq_pairs)
    let (lp, lsch, lord) = leaves[i]
    ctx.groups[gid].est_rows = lp.cost().est_rows
    ctx.groups[gid].lower_bound_cost = lp.cost().total_cost
    ctx.groups[gid].exprs.push(LeafScan(phys=lp, schema=lsch, order=lord))
    ctx.total_exprs += 1
    group_rep_schema[rs] = lsch
  }

  if k == 1 {
    return (ctx, 0)
  }

  let add_memo_pair = fn(s1 : @plan.RelSet, s2 : @plan.RelSet) -> Unit {
    let g1 = match ctx.rel_to_gid.get(s1) {
      Some(id) => id
      None => return
    }
    let g2 = match ctx.rel_to_gid.get(s2) {
      Some(id) => id
      None => return
    }
    let sch1 = match group_rep_schema.get(s1) {
      Some(s) => s
      None => return
    }
    let sch2 = match group_rep_schema.get(s2) {
      Some(s) => s
      None => return
    }
    let s_union = s1.union(s2)
    let app : Array[@plan.BExpr] = []
    for jp in preds {
      if jp.rel_mask.is_subset_of(s_union) &&
        !jp.rel_mask.is_subset_of(s1) &&
        !jp.rel_mask.is_subset_of(s2) {
        append_unique_pred(app, jp.expr)
      }
    }
    let jcond : @plan.BExpr? = if app.is_empty() {
      None
    } else {
      Some(@plan.combine_conjuncts(app))
    }
    let jkind : @sql.JoinKind = if jcond is None { Cross } else { Inner }
    let (lk12, rk12, res12) = extract_equi_join_keys(jcond, sch1, sch2)
    let est_u = @stats.estimate_join_cardinality(
      ctx.groups[g1].est_rows,
      ctx.groups[g2].est_rows,
      lk12,
      rk12,
      res12,
      jkind,
      stats,
      schema_map,
    )
    let is_new = !ctx.rel_to_gid.contains(s_union)
    let gu = ctx.get_or_create_group(s_union, eq_pairs)
    if is_new {
      ctx.groups[gu].est_rows = est_u
      let comb : Array[@plan.ColMeta] = []
      for c in sch1 {
        comb.push(c)
      }
      for c in sch2 {
        comb.push(c)
      }
      group_rep_schema[s_union] = comb
      ctx.groups[gu].lower_bound_cost = 1.0e30
    }
    let cand_lb = ctx.groups[g1].lower_bound_cost +
      ctx.groups[g2].lower_bound_cost +
      min_join_local_cost(ctx.groups[g1].est_rows, ctx.groups[g2].est_rows)
    if cand_lb < ctx.groups[gu].lower_bound_cost {
      ctx.groups[gu].lower_bound_cost = cand_lb
    }

    let (lkc_12, rkc_12, pure_12) = extract_pure_col_keys(lk12, rk12)
    ctx.groups[gu].exprs.push(
      InnerJoinExpr(
        left_gid=g1,
        right_gid=g2,
        cond=jcond,
        lkeys_col=lkc_12,
        rkeys_col=rkc_12,
        is_pure_col_equi=pure_12,
      ),
    )
    ctx.groups[gu].exprs.push(
      InnerJoinExpr(
        left_gid=g2,
        right_gid=g1,
        cond=jcond,
        lkeys_col=rkc_12,
        rkeys_col=lkc_12,
        is_pure_col_equi=pure_12,
      ),
    )
    ctx.total_exprs += 2
  }

  populate_memo_dphyp(k, edges, ctx.rel_to_gid, add_memo_pair)

  let full_set = prefix_mask_upto(k - 1)
  if !ctx.rel_to_gid.contains(full_set) {
    let mut rem = full_set
    let comps : Array[@plan.RelSet] = []
    while !rem.is_empty() {
      let seed = lowest_rel_idx(rem)
      let mut best_sub = @plan.RelSet::singleton(seed)
      let mut best_cnt = 1
      for mask, _ in ctx.rel_to_gid {
        if mask.contains_rel(seed) &&
          mask.is_subset_of(rem) &&
          mask.count() > best_cnt {
          best_sub = mask
          best_cnt = mask.count()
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

  let root_gid = match ctx.rel_to_gid.get(full_set) {
    Some(id) => id
    None => raise @types.PlanError("Cascades Memo missing root group")
  }
  (ctx, root_gid)
}

///|
/// Build a Cascades `Memo` over an `Inner`/`Cross` join hypergraph and run top-down
/// property-driven optimization with optional Branch-and-Bound pruning.
pub fn solve_cascades_join_cluster(
  leaves : Array[
    (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey]),
  ],
  raw_conjuncts : Array[@plan.BExpr],
  req_order : Array[@plan.SortKey],
  stats : @stats.StatsCatalog,
  rec_sub : (@plan.LogicalPlan) -> @plan.PhysicalPlan raise @types.SqlOptError,
  enable_pruning~ : Bool = true,
) -> CascadesPlanResult raise @types.SqlOptError {
  let (ctx, root_gid) = build_cascades_memo_ctx(
    leaves, raw_conjuncts, stats, rec_sub, enable_pruning,
  )
  let win = match ctx.optimize_group(root_gid, req_order, 1.0e30) {
    Some(w) => w
    None => raise @types.PlanError("Cascades failed to optimize root group")
  }
  {
    physical: win.0,
    schema: win.1,
    delivered_order: win.2,
    memo_groups: ctx.groups.length(),
    memo_exprs: ctx.total_exprs,
    tasks_explored: ctx.tasks_explored,
    branches_pruned: ctx.branches_pruned,
  }
}

///|
fn populate_memo_cmp_rec(
  s1 : @plan.RelSet,
  s2 : @plan.RelSet,
  excl : @plan.RelSet,
  edges : Array[HyperEdge],
  known : Map[@plan.RelSet, Int32],
  on_pair : (@plan.RelSet, @plan.RelSet) -> Unit,
) -> Unit {
  let nb = hypergraph_neighborhood(s2, excl, edges)
  if nb.is_empty() {
    return
  }
  let subsets = expand_nonempty_subsets(relset_elements_asc(nb))
  for sub in subsets {
    let s2_next = s2.union(sub)
    if known.contains(s2_next) && are_connected_by_hyperedge(s1, s2_next, edges) {
      on_pair(s1, s2_next)
    }
  }
  let new_excl = excl.union(nb)
  for sub in subsets {
    populate_memo_cmp_rec(s1, s2.union(sub), new_excl, edges, known, on_pair)
  }
}

///|
fn populate_memo_emit_csg(
  s1 : @plan.RelSet,
  edges : Array[HyperEdge],
  known : Map[@plan.RelSet, Int32],
  on_pair : (@plan.RelSet, @plan.RelSet) -> Unit,
) -> Unit {
  let min_s1 = lowest_rel_idx(s1)
  let excl = s1.union(prefix_mask_upto(min_s1))
  let nb = hypergraph_neighborhood(s1, excl, edges)
  if nb.is_empty() {
    return
  }
  let nb_asc = relset_elements_asc(nb)
  let mut idx = nb_asc.length() - 1
  while idx >= 0 {
    let v2 = nb_asc[idx]
    let s2 = @plan.RelSet::singleton(v2)
    if are_connected_by_hyperedge(s1, s2, edges) {
      on_pair(s1, s2)
    }
    let mut b_local = excl
    for w in nb_asc {
      if w <= v2 {
        b_local = b_local.union(@plan.RelSet::singleton(w))
      }
    }
    populate_memo_cmp_rec(s1, s2, b_local, edges, known, on_pair)
    idx -= 1
  }
}

///|
fn populate_memo_csg_rec(
  s1 : @plan.RelSet,
  excl : @plan.RelSet,
  edges : Array[HyperEdge],
  known : Map[@plan.RelSet, Int32],
  on_pair : (@plan.RelSet, @plan.RelSet) -> Unit,
) -> Unit {
  let nb = hypergraph_neighborhood(s1, excl, edges)
  if nb.is_empty() {
    return
  }
  let subsets = expand_nonempty_subsets(relset_elements_asc(nb))
  for sub in subsets {
    let s_next = s1.union(sub)
    if known.contains(s_next) {
      populate_memo_emit_csg(s_next, edges, known, on_pair)
    }
  }
  let new_excl = excl.union(nb)
  for sub in subsets {
    populate_memo_csg_rec(s1.union(sub), new_excl, edges, known, on_pair)
  }
}

///|
fn populate_memo_dphyp(
  k : Int32,
  edges : Array[HyperEdge],
  known : Map[@plan.RelSet, Int32],
  on_pair : (@plan.RelSet, @plan.RelSet) -> Unit,
) -> Unit {
  let mut v = k - 1
  while v >= 0 {
    let sv = @plan.RelSet::singleton(v)
    populate_memo_emit_csg(sv, edges, known, on_pair)
    populate_memo_csg_rec(sv, prefix_mask_upto(v), edges, known, on_pair)
    v -= 1
  }
}

///|
/// Full `O4_Cascades` plan optimizer propagating required `OrderSpec` top-down
/// across `LSort`, `LAggregate` (`PStreamAggregate` vs `PHashAggregate`), `LJoin`
/// (`PMergeJoin` vs `PHashJoin`, including `Semi`/`Anti`/`Left` merge joins!), and `RangeScan`.
pub fn optimize_cascades(
  plan : @plan.LogicalPlan,
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  req_order~ : Array[@plan.SortKey] = [],
  limit_hint~ : Int32? = None,
  enable_pruning~ : Bool = true,
) -> CascadesPlanResult raise @types.SqlOptError {
  let rec_sub = fn(
    sub : @plan.LogicalPlan,
  ) -> @plan.PhysicalPlan raise @types.SqlOptError {
    let rw = pushdown_semi_anti_joins(rewrite_logical(sub))
    optimize_cascades(rw, catalog, stats, enable_pruning~).physical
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
      let (sp, sch, deliv) = lower_cascades_scan(
        table_name, table_alias, pushed_preds, out_cols, catalog, stats, rec_sub,
      )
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
      let child = optimize_cascades(
        input,
        catalog,
        stats,
        req_order~,
        enable_pruning~,
      )
      let ppred = @plan.compile_pexpr(pred, child.schema, rec_sub)
      let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
      for c in child.schema {
        schema_map[c.col_id] = c
      }
      let sel = @stats.estimate_expr_selectivity(pred, stats, schema_map)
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
      let child = optimize_cascades(
        input,
        catalog,
        stats,
        req_order=eff_child_req,
        limit_hint=forward_limit,
        enable_pruning~,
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
      let pexprs : Array[@plan.PExpr] = []
      for pair in exprs {
        pexprs.push(@plan.compile_pexpr(pair.1, child.schema, rec_sub))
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
        // Forward `limit_hint` ONLY if `input` is an `LAggregate` whose group keys
        // cover `sort_req` (so `PStreamAggregate` is guaranteed to elide `PSort`!)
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
        let child = optimize_cascades(
          input,
          catalog,
          stats,
          req_order=sort_req,
          limit_hint=if can_push_limit { limit_hint } else { None },
          enable_pruning~,
        )
        if order_satisfies(child.delivered_order, sort_req, empty_eq) {
          return child
        }
        let pitems : Array[@plan.PSortItem] = []
        for it in items {
          pitems.push({
            expr: @plan.compile_pexpr(it.expr, child.schema, rec_sub),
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
      let child = optimize_cascades(
        input,
        catalog,
        stats,
        req_order=[],
        enable_pruning~,
      )
      let pitems : Array[@plan.PSortItem] = []
      for it in items {
        pitems.push({
          expr: @plan.compile_pexpr(it.expr, child.schema, rec_sub),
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
      let child = optimize_cascades(
        input,
        catalog,
        stats,
        req_order=[],
        enable_pruning~,
      )
      let pspecs : Array[@plan.PWindowSpec] = []
      for spec in specs {
        let parg : @plan.PExpr? = match spec.arg {
          Some(a) => Some(@plan.compile_pexpr(a, child.schema, rec_sub))
          None => None
        }
        let ppart : Array[@plan.PExpr] = []
        for p in spec.partition_by {
          ppart.push(@plan.compile_pexpr(p, child.schema, rec_sub))
        }
        let pord : Array[@plan.PSortItem] = []
        for o in spec.order_by {
          pord.push({
            expr: @plan.compile_pexpr(o.expr, child.schema, rec_sub),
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

      // Single-Memo Multi-Property Reuse (`Audit-4-Bug-1` fix):
      // When `input` is an `Inner`/`Cross` join cluster, build ONE `CascadesMemoCtx`
      // and solve BOTH `[]` (for `PHashAggregate`) and `stream_req` (for `PStreamAggregate`)
      // on the same shared Memo with tight upper-bound pruning!
      let mut shared_memo : (CascadesMemoCtx, Int32, Int32, Int32, Int32, Int32)? = None
      let child_any = match input {
        LJoin(kind=Inner | Cross, ..) => {
          let vertices : Array[@plan.LogicalPlan] = []
          let raw_conjuncts : Array[@plan.BExpr] = []
          flatten_inner_join_cluster(input, vertices, raw_conjuncts)
          if vertices.length() <= 16 {
            let leaves : Array[
              (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey]),
            ] = []
            let mut sg = 0
            let mut se = 0
            let mut st = 0
            let mut sp = 0
            for v in vertices {
              let vr = optimize_cascades(
                v,
                catalog,
                stats,
                req_order=[],
                enable_pruning~,
              )
              leaves.push((vr.physical, vr.schema, vr.delivered_order))
              sg += vr.memo_groups
              se += vr.memo_exprs
              st += vr.tasks_explored
              sp += vr.branches_pruned
            }
            let (ctx, rgid) = build_cascades_memo_ctx(
              leaves, raw_conjuncts, stats, rec_sub, enable_pruning,
            )
            shared_memo = Some((ctx, rgid, sg, se, st, sp))
            let win_any = match ctx.optimize_group(rgid, [], 1.0e30) {
              Some(w) => w
              None => raise @types.PlanError("Cascades Memo root Any failed")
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
            optimize_cascades(
              input,
              catalog,
              stats,
              req_order=[],
              enable_pruning~,
            )
          }
        }
        _ =>
          optimize_cascades(
            input,
            catalog,
            stats,
            req_order=[],
            enable_pruning~,
          )
      }

      let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
      for c in child_any.schema {
        schema_map[c.col_id] = c
      }
      let gexprs : Array[@plan.PExpr] = []
      let mut est_groups = 1.0
      for gk in group_keys {
        gexprs.push(@plan.compile_pexpr(gk.1, child_any.schema, rec_sub))
        match gk.1 {
          Col(cid) =>
            est_groups *= @stats.col_ndv_estimate(stats, schema_map, cid)
          _ => est_groups *= 10.0
        }
      }
      let paggs_any : Array[@plan.PAggSpec] = []
      for ag in aggs {
        let parg : @plan.PExpr? = match ag.arg {
          Some(a) => Some(@plan.compile_pexpr(a, child_any.schema, rec_sub))
          None => None
        }
        paggs_any.push({ func: ag.func, distinct: ag.distinct, arg: parg, })
      }
      let cc_any = child_any.physical.cost()
      let est_rows = if gexprs.is_empty() {
        1.0
      } else if est_groups < cc_any.est_rows {
        if est_groups < 1.0 {
          1.0
        } else {
          est_groups
        }
      } else if cc_any.est_rows < 1.0 {
        1.0
      } else {
        cc_any.est_rows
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

      if all_group_cols {
        let stream_req : Array[@plan.SortKey] = []
        let used_g : Array[Bool] = Array::make(in_group_cids.length(), false)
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
          match shared_memo {
            Some((ctx, rgid, sg, se, st, sp)) =>
              match
                ctx.optimize_group(
                  rgid,
                  stream_req,
                  hash_final.cost().total_cost,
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
            None =>
              Some(
                optimize_cascades(
                  input,
                  catalog,
                  stats,
                  req_order=stream_req,
                  enable_pruning~,
                ),
              )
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
                    Some(@plan.compile_pexpr(a, child_ord.schema, rec_sub))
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
      if vertices.length() <= 16 {
        let leaves : Array[
          (@plan.PhysicalPlan, Array[@plan.ColMeta], Array[@plan.SortKey]),
        ] = []
        let mut sub_g = 0
        let mut sub_e = 0
        let mut sub_t = 0
        let mut sub_p = 0
        for v in vertices {
          let vr = optimize_cascades(
            v,
            catalog,
            stats,
            req_order=[],
            enable_pruning~,
          )
          leaves.push((vr.physical, vr.schema, vr.delivered_order))
          sub_g += vr.memo_groups
          sub_e += vr.memo_exprs
          sub_t += vr.tasks_explored
          sub_p += vr.branches_pruned
        }
        let cr = solve_cascades_join_cluster(
          leaves,
          raw_conjuncts,
          req_order,
          stats,
          rec_sub,
          enable_pruning~,
        )
        {
          physical: cr.physical,
          schema: cr.schema,
          delivered_order: cr.delivered_order,
          memo_groups: sub_g + cr.memo_groups,
          memo_exprs: sub_e + cr.memo_exprs,
          tasks_explored: sub_t + cr.tasks_explored,
          branches_pruned: sub_p + cr.branches_pruned,
        }
      } else {
        let (p, sch, pairs) = lower_dphyp_cbo(plan, catalog, stats)
        {
          physical: p,
          schema: sch,
          delivered_order: [],
          memo_groups: 1,
          memo_exprs: pairs,
          tasks_explored: 1,
          branches_pruned: 0,
        }
      }
    }
    LJoin(left~, right~, kind~, cond~, ..) => {
      let left_sch = left.schema()
      let mut left_covers_req = !req_order.is_empty()
      for sk in req_order {
        if find_col_slot(left_sch, sk.col_id) is None {
          left_covers_req = false
          break
        }
      }
      let lr_any = optimize_cascades(
        left,
        catalog,
        stats,
        req_order=if left_covers_req { req_order } else { [] },
        enable_pruning~,
      )
      let rr_any = optimize_cascades(
        right,
        catalog,
        stats,
        req_order=[],
        enable_pruning~,
      )
      let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
      for c in lr_any.schema {
        schema_map[c.col_id] = c
      }
      for c in rr_any.schema {
        schema_map[c.col_id] = c
      }
      let (lkeys_b, rkeys_b, res_b) = extract_equi_join_keys(
        cond,
        lr_any.schema,
        rr_any.schema,
      )
      let est_rows = @stats.estimate_join_cardinality(
        lr_any.physical.cost().est_rows,
        rr_any.physical.cost().est_rows,
        lkeys_b,
        rkeys_b,
        res_b,
        kind,
        stats,
        schema_map,
      )
      let hj = build_hash_or_nl_join(
        lr_any.physical,
        rr_any.physical,
        lr_any.schema,
        rr_any.schema,
        kind,
        cond,
        Some(est_rows),
        rec_sub,
        allow_cbo=true,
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
        let lr_ord = if order_satisfies(lr_any.delivered_order, req_l, empty_eq) {
          lr_any
        } else {
          optimize_cascades(
            left,
            catalog,
            stats,
            req_order=req_l,
            enable_pruning~,
          )
        }
        let rr_ord = if order_satisfies(rr_any.delivered_order, req_r, empty_eq) {
          rr_any
        } else {
          optimize_cascades(
            right,
            catalog,
            stats,
            req_order=req_r,
            enable_pruning~,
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
          let full_comb : Array[@plan.ColMeta] = []
          for c in lr_ord.schema {
            full_comb.push(c)
          }
          for c in rr_ord.schema {
            full_comb.push(c)
          }
          let res_p : @plan.PExpr? = match res_b {
            Some(rb) => Some(@plan.compile_pexpr(rb, full_comb, rec_sub))
            None => None
          }
          let merge_local = (
              lr_ord.physical.cost().est_rows + rr_ord.physical.cost().est_rows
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

      {
        physical: best_hj,
        schema: out_sch,
        delivered_order: best_hj_ord,
        memo_groups: lr_any.memo_groups + rr_any.memo_groups + 1,
        memo_exprs: lr_any.memo_exprs + rr_any.memo_exprs + 2,
        tasks_explored: lr_any.tasks_explored + rr_any.tasks_explored + 1,
        branches_pruned: lr_any.branches_pruned + rr_any.branches_pruned,
      }
    }
    LDistinct(input~, ..) => {
      let child = optimize_cascades(
        input,
        catalog,
        stats,
        req_order=[],
        enable_pruning~,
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
      let child = optimize_cascades(
        input,
        catalog,
        stats,
        req_order=[],
        limit_hint=sub_limit,
        enable_pruning~,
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
      let f = optimize_cascades(
        first,
        catalog,
        stats,
        req_order=[],
        enable_pruning~,
      )
      let bphys : Array[(@sql.SetOpKind, @plan.PhysicalPlan)] = []
      let mut total_cost = f.physical.cost().total_cost
      let mut est_rows = f.physical.cost().est_rows
      let mut memo_groups = f.memo_groups
      let mut memo_exprs = f.memo_exprs
      let mut tasks_explored = f.tasks_explored
      let mut branches_pruned = f.branches_pruned
      for pair in ops {
        let b = optimize_cascades(
          pair.1,
          catalog,
          stats,
          req_order=[],
          enable_pruning~,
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
