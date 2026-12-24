///|
/// Round 3 (`O3_DPhypCBO`): Moerkotte-Neumann `DPhyp` Hypergraph Bushy Join Optimizer
/// - SemiJoin / AntiJoin pushdown into Inner join clusters (`(A ⋈ B) ⋉ S -> (A ⋉ S) ⋈ B`)
/// - Join equivalence-class predicate closure (`a = b AND b = c => a = c`)
/// - Exact `DPhyp` connected-subgraph / complement enumeration (`EmitCsg`, `EnumerateCsgRec`,
///   `EmitCsgCmp`) over `#valtype` `RelSet` 64-bit hypergraphs (handling both binary edges
///   and multi-relation hyperedges `R_u -> R_v`, plus disconnected cross-join components)
/// - MCV + 16-bucket Equi-Depth Histogram cardinality & dynamic runtime-filter costing

///|
/// Push `SemiJoin` and `AntiJoin` down into `Inner` / `Cross` join inputs whenever
/// the correlation condition references only one side of the inner join:
/// `(A ⋈ B) ⋉_{p(A, S)} S  ===>  (A ⋉_{p(A, S)} S) ⋈ B`.
pub fn pushdown_semi_anti_joins(plan : @plan.LogicalPlan) -> @plan.LogicalPlan {
  match plan {
    LSingleRow(..) | LScan(..) => plan
    LFilter(input~, pred~, ..) => {
      let c = pushdown_semi_anti_joins(input)
      LFilter(input=c, pred~, out_cols=c.schema().copy())
    }
    LProject(input~, exprs~, out_cols~) =>
      LProject(input=pushdown_semi_anti_joins(input), exprs~, out_cols~)
    LAggregate(input~, group_keys~, aggs~, out_cols~) =>
      LAggregate(
        input=pushdown_semi_anti_joins(input),
        group_keys~,
        aggs~,
        out_cols~,
      )
    LSort(input~, items~, ..) => {
      let c = pushdown_semi_anti_joins(input)
      LSort(input=c, items~, out_cols=c.schema().copy())
    }
    LWindow(input~, specs~, out_cols~) => {
      let c = pushdown_semi_anti_joins(input)
      if physical_equal(c, input) {
        plan
      } else {
        LWindow(input=c, specs~, out_cols~)
      }
    }
    LDistinct(input~, ..) => {
      let c = pushdown_semi_anti_joins(input)
      LDistinct(input=c, out_cols=c.schema().copy())
    }
    LLimit(input~, limit~, offset~, ..) => {
      let c = pushdown_semi_anti_joins(input)
      LLimit(input=c, limit~, offset~, out_cols=c.schema().copy())
    }
    LSetOp(first~, ops~, out_cols~) => {
      let nf = pushdown_semi_anti_joins(first)
      let nops : Array[(@sql.SetOpKind, @plan.LogicalPlan)] = []
      for pair in ops {
        nops.push((pair.0, pushdown_semi_anti_joins(pair.1)))
      }
      LSetOp(first=nf, ops=nops, out_cols~)
    }
    LJoin(left~, right~, kind~, cond~, ..) => {
      let l = pushdown_semi_anti_joins(left)
      let r = pushdown_semi_anti_joins(right)
      if (kind == Semi || kind == Anti) && cond is Some(sc) {
        match l {
          LJoin(left=il, right=ir, kind=Inner | Cross as ikind, cond=icond, ..) => {
            let il_avail = schema_col_set(il.schema())
            let ir_avail = schema_col_set(ir.schema())
            let r_avail = schema_col_set(r.schema())
            let il_plus_r : Map[@plan.ColId, Bool] = Map([])
            for k, v in il_avail {
              il_plus_r[k] = v
            }
            for k, v in r_avail {
              il_plus_r[k] = v
            }
            let ir_plus_r : Map[@plan.ColId, Bool] = Map([])
            for k, v in ir_avail {
              ir_plus_r[k] = v
            }
            for k, v in r_avail {
              ir_plus_r[k] = v
            }
            if expr_covered_by(sc, il_plus_r) && !expr_covered_by(sc, r_avail) {
              let pushed = pushdown_semi_anti_joins(
                LJoin(
                  left=il,
                  right=r,
                  kind~,
                  cond=Some(sc),
                  out_cols=il.schema().copy(),
                ),
              )
              let comb : Array[@plan.ColMeta] = []
              for c in pushed.schema() {
                comb.push(c)
              }
              for c in ir.schema() {
                comb.push(c)
              }
              return LJoin(
                left=pushed,
                right=ir,
                kind=ikind,
                cond=icond,
                out_cols=comb,
              )
            } else if expr_covered_by(sc, ir_plus_r) &&
              !expr_covered_by(sc, r_avail) {
              let pushed = pushdown_semi_anti_joins(
                LJoin(
                  left=ir,
                  right=r,
                  kind~,
                  cond=Some(sc),
                  out_cols=ir.schema().copy(),
                ),
              )
              let comb : Array[@plan.ColMeta] = []
              for c in il.schema() {
                comb.push(c)
              }
              for c in pushed.schema() {
                comb.push(c)
              }
              return LJoin(
                left=il,
                right=pushed,
                kind=ikind,
                cond=icond,
                out_cols=comb,
              )
            }
          }
          _ => ()
        }
      }
      let new_out : Array[@plan.ColMeta] = if kind == Semi || kind == Anti {
        l.schema().copy()
      } else {
        combine_join_schemas_kind(l.schema(), r.schema(), kind)
      }
      LJoin(left=l, right=r, kind~, cond~, out_cols=new_out)
    }
  }
}

///|
priv struct HyperEdge {
  u_set : @plan.RelSet
  v_set : @plan.RelSet
}

///|
priv struct JoinPredicate {
  rel_mask : @plan.RelSet
  expr : @plan.BExpr
}

///|
fn lowest_rel_idx(s : @plan.RelSet) -> Int32 {
  s.bits.ctz()
}

///|
/// Bitmask `{0, 1, ..., v}` inclusive (`(1UL << (v + 1)) - 1`).
fn prefix_mask_upto(v : Int32) -> @plan.RelSet {
  if v < 0 {
    @plan.RelSet::empty()
  } else if v >= 63 {
    { bits: 0xffffffffffffffffUL, }
  } else {
    { bits: (1UL << (v + 1)) - 1UL, }
  }
}

///|
fn relset_elements_asc(s : @plan.RelSet) -> Array[Int32] {
  let out : Array[Int32] = []
  let mut bits = s.bits
  while bits != 0UL {
    let idx = bits.ctz()
    out.push(idx)
    bits = bits & (bits - 1UL)
  }
  out
}

///|
fn flatten_inner_join_cluster(
  plan : @plan.LogicalPlan,
  vertices : Array[@plan.LogicalPlan],
  conjuncts : Array[@plan.BExpr],
) -> Unit {
  match plan {
    LJoin(left~, right~, kind=Inner | Cross, cond~, ..) => {
      flatten_inner_join_cluster(left, vertices, conjuncts)
      flatten_inner_join_cluster(right, vertices, conjuncts)
      match cond {
        Some(c) => @plan.split_conjuncts(c, conjuncts)
        None => ()
      }
    }
    _ => vertices.push(plan)
  }
}

///|
fn hypergraph_neighborhood(
  s : @plan.RelSet,
  excl : @plan.RelSet,
  edges : Array[HyperEdge],
) -> @plan.RelSet {
  let mut nb = @plan.RelSet::empty()
  for e in edges {
    if e.u_set.is_subset_of(s) &&
      !e.v_set.overlaps(s) &&
      !e.v_set.overlaps(excl) {
      nb = nb.union(@plan.RelSet::singleton(lowest_rel_idx(e.v_set)))
    } else if e.v_set.is_subset_of(s) &&
      !e.u_set.overlaps(s) &&
      !e.u_set.overlaps(excl) {
      nb = nb.union(@plan.RelSet::singleton(lowest_rel_idx(e.u_set)))
    }
  }
  nb
}

///|
fn are_connected_by_hyperedge(
  s1 : @plan.RelSet,
  s2 : @plan.RelSet,
  edges : Array[HyperEdge],
) -> Bool {
  for e in edges {
    if (e.u_set.is_subset_of(s1) && e.v_set.is_subset_of(s2)) ||
      (e.v_set.is_subset_of(s1) && e.u_set.is_subset_of(s2)) {
      return true
    }
  }
  false
}

///|
fn expand_nonempty_subsets(elems : Array[Int32]) -> Array[@plan.RelSet] {
  let m = elems.length()
  let out : Array[@plan.RelSet] = []
  if m == 0 {
    return out
  }
  // Cap subset explosion if a star hub has > 12 simultaneous unvisited neighbors
  let eff_m = if m > 12 { 12 } else { m }
  let limit = 1 << eff_m
  for mask in 1..<limit {
    let mut rs = @plan.RelSet::empty()
    for bit in 0..<eff_m {
      if ((mask >> bit) & 1) != 0 {
        rs = rs.union(@plan.RelSet::singleton(elems[bit]))
      }
    }
    out.push(rs)
  }
  out
}

///|
priv struct DPhypCtx {
  dp : Map[@plan.RelSet, (@plan.PhysicalPlan, Array[@plan.ColMeta])]
  edges : Array[HyperEdge]
  preds : Array[JoinPredicate]
  schema_map : Map[@plan.ColId, @plan.ColMeta]
  stats : @stats.StatsCatalog
  rec_sub : (@plan.LogicalPlan) -> @plan.PhysicalPlan raise @types.SqlOptError
  mut pairs_evaluated : Int32
}

///|
fn DPhypCtx::emit_csg_cmp(
  self : DPhypCtx,
  s1 : @plan.RelSet,
  s2 : @plan.RelSet,
) -> Unit raise @types.SqlOptError {
  self.pairs_evaluated += 1
  let (p1, sch1) = match self.dp.get(s1) {
    Some(x) => x
    None => return
  }
  let (p2, sch2) = match self.dp.get(s2) {
    Some(x) => x
    None => return
  }
  let s_union = s1.union(s2)
  let applicable : Array[@plan.BExpr] = []
  for jp in self.preds {
    if jp.rel_mask.is_subset_of(s_union) &&
      !jp.rel_mask.is_subset_of(s1) &&
      !jp.rel_mask.is_subset_of(s2) {
      append_unique_pred(applicable, jp.expr)
    }
  }
  let jcond : @plan.BExpr? = if applicable.is_empty() {
    None
  } else {
    Some(@plan.combine_conjuncts(applicable))
  }
  // Place smaller estimated relation on `left` canonically for clean plan trees
  let (left_p, left_sch, right_p, right_sch) = if p1.cost().est_rows <=
    p2.cost().est_rows {
    (p1, sch1, p2, sch2)
  } else {
    (p2, sch2, p1, sch1)
  }
  let (lkeys_b, rkeys_b, res_b) = extract_equi_join_keys(
    jcond, left_sch, right_sch,
  )
  let jkind : @sql.JoinKind = if jcond is None { Cross } else { Inner }
  let est_rows = @stats.estimate_join_cardinality(
    left_p.cost().est_rows,
    right_p.cost().est_rows,
    lkeys_b,
    rkeys_b,
    res_b,
    jkind,
    self.stats,
    self.schema_map,
  )
  let cand_phys = build_hash_or_nl_join(
    left_p,
    right_p,
    left_sch,
    right_sch,
    jkind,
    jcond,
    Some(est_rows),
    self.rec_sub,
    allow_cbo=true,
  )
  let should_update = match self.dp.get(s_union) {
    Some((existing_p, _)) =>
      cand_phys.cost().total_cost < existing_p.cost().total_cost
    None => true
  }
  if should_update {
    let comb_sch : Array[@plan.ColMeta] = []
    for c in left_sch {
      comb_sch.push(c)
    }
    for c in right_sch {
      comb_sch.push(c)
    }
    self.dp[s_union] = (cand_phys, comb_sch)
  }
}

///|
fn DPhypCtx::enumerate_cmp_rec(
  self : DPhypCtx,
  s1 : @plan.RelSet,
  s2 : @plan.RelSet,
  excl : @plan.RelSet,
) -> Unit raise @types.SqlOptError {
  let nb = hypergraph_neighborhood(s2, excl, self.edges)
  if nb.is_empty() {
    return
  }
  let subsets = expand_nonempty_subsets(relset_elements_asc(nb))
  for sub in subsets {
    let s2_next = s2.union(sub)
    if self.dp.contains(s2_next) &&
      are_connected_by_hyperedge(s1, s2_next, self.edges) {
      self.emit_csg_cmp(s1, s2_next)
    }
  }
  let new_excl = excl.union(nb)
  for sub in subsets {
    self.enumerate_cmp_rec(s1, s2.union(sub), new_excl)
  }
}

///|
fn DPhypCtx::emit_csg(
  self : DPhypCtx,
  s1 : @plan.RelSet,
) -> Unit raise @types.SqlOptError {
  let min_s1 = lowest_rel_idx(s1)
  let excl = s1.union(prefix_mask_upto(min_s1))
  let nb = hypergraph_neighborhood(s1, excl, self.edges)
  if nb.is_empty() {
    return
  }
  let nb_asc = relset_elements_asc(nb)
  // Iterate `v2` in descending order per Moerkotte-Neumann Figure 5!
  let mut idx = nb_asc.length() - 1
  while idx >= 0 {
    let v2 = nb_asc[idx]
    let s2 = @plan.RelSet::singleton(v2)
    if are_connected_by_hyperedge(s1, s2, self.edges) {
      self.emit_csg_cmp(s1, s2)
    }
    // Only forbid neighbors in `nb` with index `<= v2` (preserving intermediate vertices `> min_s1`!)
    let mut b_local = excl
    for w in nb_asc {
      if w <= v2 {
        b_local = b_local.union(@plan.RelSet::singleton(w))
      }
    }
    self.enumerate_cmp_rec(s1, s2, b_local)
    idx -= 1
  }
}

///|
fn DPhypCtx::enumerate_csg_rec(
  self : DPhypCtx,
  s1 : @plan.RelSet,
  excl : @plan.RelSet,
) -> Unit raise @types.SqlOptError {
  let nb = hypergraph_neighborhood(s1, excl, self.edges)
  if nb.is_empty() {
    return
  }
  let subsets = expand_nonempty_subsets(relset_elements_asc(nb))
  for sub in subsets {
    let s_next = s1.union(sub)
    if self.dp.contains(s_next) {
      self.emit_csg(s_next)
    }
  }
  let new_excl = excl.union(nb)
  for sub in subsets {
    self.enumerate_csg_rec(s1.union(sub), new_excl)
  }
}

///|
/// Run Moerkotte-Neumann `DPhyp` over an `Inner`/`Cross` join hypergraph.
/// Returns `(optimal_physical_plan, output_schema, evaluated_csg_cmp_pairs)`.
pub fn solve_dphyp_join_cluster(
  vertices_phys : Array[(@plan.PhysicalPlan, Array[@plan.ColMeta])],
  raw_conjuncts : Array[@plan.BExpr],
  stats : @stats.StatsCatalog,
  rec_sub : (@plan.LogicalPlan) -> @plan.PhysicalPlan raise @types.SqlOptError,
) -> (@plan.PhysicalPlan, Array[@plan.ColMeta], Int32) raise @types.SqlOptError {
  let k = vertices_phys.length()
  if k == 1 {
    return (vertices_phys[0].0, vertices_phys[0].1, 0)
  }
  let col_to_v : Map[@plan.ColId, Int32] = Map([])
  let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
  for i in 0..<k {
    for c in vertices_phys[i].1 {
      col_to_v[c.col_id] = i
      schema_map[c.col_id] = c
    }
  }
  let closed_conjuncts = infer_transitive_predicates(raw_conjuncts)
  let preds : Array[JoinPredicate] = []
  let edges : Array[HyperEdge] = []
  let const_preds : Array[@plan.BExpr] = []
  let vertex_preds : Array[Array[@plan.BExpr]] = Array::makei(k, fn(_i) { [] })
  for p in closed_conjuncts {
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
      append_unique_pred(const_preds, p)
    } else if deg == 1 {
      append_unique_pred(vertex_preds[lowest_rel_idx(rmask)], p)
    } else {
      preds.push({ rel_mask: rmask, expr: p, })
      let elems = relset_elements_asc(rmask)
      if deg == 2 {
        edges.push({
          u_set: @plan.RelSet::singleton(elems[0]),
          v_set: @plan.RelSet::singleton(elems[1]),
        })
      } else {
        // Multi-relation hyperedge (`deg >= 3`): add canonical undirected bipartitions `(U, R \ U)`
        // fixing `elems[0] ∈ U` so each unordered split `{U, V}` appears once!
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

  let dp : Map[@plan.RelSet, (@plan.PhysicalPlan, Array[@plan.ColMeta])] = Map([])
  for i in 0..<k {
    let (vp, vsch) = vertices_phys[i]
    let vps = vertex_preds[i]
    let eff_vp = if vps.is_empty() {
      vp
    } else {
      let vc = vp.cost()
      @plan.PhysicalPlan::PFilter(
        input=vp,
        pred=@plan.compile_pexpr(@plan.combine_conjuncts(vps), vsch, rec_sub),
        cost={
          est_rows: vc.est_rows,
          total_cost: vc.total_cost + vc.est_rows * 0.05,
        },
      )
    }
    dp[@plan.RelSet::singleton(i)] = (eff_vp, vsch)
  }
  let ctx : DPhypCtx = {
    dp,
    edges,
    preds,
    schema_map,
    stats,
    rec_sub,
    pairs_evaluated: 0,
  }

  let mut v = k - 1
  while v >= 0 {
    let sv = @plan.RelSet::singleton(v)
    ctx.emit_csg(sv)
    ctx.enumerate_csg_rec(sv, prefix_mask_upto(v))
    v -= 1
  }

  let full_set = prefix_mask_upto(k - 1)
  let (raw_win_p, win_sch) = match ctx.dp.get(full_set) {
    Some(pair) => pair
    None => {
      // Disconnected hypergraph (explicit Cross join between maximal connected components):
      // greedily merge cheapest connected components until `full_set` is reached!
      let mut remaining = full_set
      let comps : Array[@plan.RelSet] = []
      while !remaining.is_empty() {
        // Pick largest solved connected subset inside `remaining` containing `lowest_rel_idx(remaining)`
        let seed = lowest_rel_idx(remaining)
        let mut best_sub = @plan.RelSet::singleton(seed)
        let mut best_cnt = 1
        for mask, _ in ctx.dp {
          if mask.contains_rel(seed) &&
            mask.is_subset_of(remaining) &&
            mask.count() > best_cnt {
            best_sub = mask
            best_cnt = mask.count()
          }
        }
        comps.push(best_sub)
        remaining = remaining.diff(best_sub)
      }
      // Sort disconnected components by ascending estimated cardinality before Cross joining
      comps.sort_by((a, b) => {
        let ca = match ctx.dp.get(a) {
          Some((p, _)) => p.cost().est_rows
          None => 0.0
        }
        let cb = match ctx.dp.get(b) {
          Some((p, _)) => p.cost().est_rows
          None => 0.0
        }
        if ca < cb {
          -1
        } else if ca > cb {
          1
        } else {
          0
        }
      })
      let mut acc_mask = comps[0]
      for idx in 1..<comps.length() {
        ctx.emit_csg_cmp(acc_mask, comps[idx])
        acc_mask = acc_mask.union(comps[idx])
      }
      match ctx.dp.get(full_set) {
        Some(pair) => pair
        None =>
          raise @types.PlanError("DPhyp failed to construct full join plan")
      }
    }
  }
  let win_p = if const_preds.is_empty() {
    raw_win_p
  } else {
    let wc = raw_win_p.cost()
    @plan.PhysicalPlan::PFilter(
      input=raw_win_p,
      pred=@plan.compile_pexpr(
        @plan.combine_conjuncts(const_preds),
        win_sch,
        rec_sub,
      ),
      cost={ est_rows: wc.est_rows, total_cost: wc.total_cost, },
    )
  }
  (win_p, win_sch, ctx.pairs_evaluated)
}

///|
/// Lower a rewritten `LogicalPlan` using `O3_DPhypCBO`, returning `(PhysicalPlan, actual_schema)`.
pub fn lower_dphyp_cbo(
  plan : @plan.LogicalPlan,
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
) -> (@plan.PhysicalPlan, Array[@plan.ColMeta], Int32) raise @types.SqlOptError {
  let rec_sub = fn(
    sub : @plan.LogicalPlan,
  ) -> @plan.PhysicalPlan raise @types.SqlOptError {
    let rw = pushdown_semi_anti_joins(rewrite_logical(sub))
    let (sp, _, _) = lower_dphyp_cbo(rw, catalog, stats)
    sp
  }
  match plan {
    LSingleRow(out_cols~) =>
      (PSingleRow(cost=@plan.PlanCost::zero()), out_cols, 0)
    LScan(table_name~, table_alias~, pushed_preds~, out_cols~, ..) => {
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
      let ppreds : Array[@plan.PExpr] = []
      for p in ordered_preds {
        ppreds.push(@plan.compile_pexpr(p, out_cols, rec_sub))
      }
      let cost = @stats.cbo_scan_cost(
        catalog, stats, table_name, out_cols, ordered_preds,
      )
      (
        PSeqScan(
          table_name~,
          table_alias~,
          col_indices~,
          pushed_preds=ppreds,
          scan_range=None,
          use_columnar=false,
          cost~,
        ),
        out_cols,
        0,
      )
    }
    LFilter(input~, pred~, ..) => {
      let (child, c_sch, memo_cnt) = lower_dphyp_cbo(input, catalog, stats)
      let ppred = @plan.compile_pexpr(pred, c_sch, rec_sub)
      let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
      for c in c_sch {
        schema_map[c.col_id] = c
      }
      let sel = @stats.estimate_expr_selectivity(pred, stats, schema_map)
      let cc = child.cost()
      let est_rows = if cc.est_rows * sel < 0.5 && cc.est_rows > 0.0 {
        0.5
      } else {
        cc.est_rows * sel
      }
      let cost : @plan.PlanCost = {
        est_rows,
        total_cost: cc.total_cost + cc.est_rows * 0.2,
      }
      (PFilter(input=child, pred=ppred, cost~), c_sch, memo_cnt)
    }
    LProject(input~, exprs~, out_cols~) => {
      let (child, c_sch, memo_cnt) = lower_dphyp_cbo(input, catalog, stats)
      let pexprs : Array[@plan.PExpr] = []
      for pair in exprs {
        pexprs.push(@plan.compile_pexpr(pair.1, c_sch, rec_sub))
      }
      let cc = child.cost()
      let cost : @plan.PlanCost = {
        est_rows: cc.est_rows,
        total_cost: cc.total_cost +
        cc.est_rows * 0.04 * pexprs.length().to_double(),
      }
      (PProject(input=child, exprs=pexprs, cost~), out_cols, memo_cnt)
    }
    LJoin(kind=Inner | Cross, ..) => {
      let vertices : Array[@plan.LogicalPlan] = []
      let raw_conjuncts : Array[@plan.BExpr] = []
      flatten_inner_join_cluster(plan, vertices, raw_conjuncts)
      if vertices.length() <= 16 {
        let v_phys : Array[(@plan.PhysicalPlan, Array[@plan.ColMeta])] = []
        let mut sub_pairs = 0
        for v in vertices {
          let (vp, vsch, scnt) = lower_dphyp_cbo(v, catalog, stats)
          v_phys.push((vp, vsch))
          sub_pairs += scnt
        }
        let (win_p, win_sch, cluster_pairs) = solve_dphyp_join_cluster(
          v_phys, raw_conjuncts, stats, rec_sub,
        )
        (win_p, win_sch, sub_pairs + cluster_pairs)
      } else {
        // Fallback for very wide (>16-way) joins
        match plan {
          LJoin(left~, right~, kind~, cond~, ..) => {
            let (lp, lsch, c1) = lower_dphyp_cbo(left, catalog, stats)
            let (rp, rsch, c2) = lower_dphyp_cbo(right, catalog, stats)
            let jp = build_hash_or_nl_join(
              lp,
              rp,
              lsch,
              rsch,
              kind,
              cond,
              None,
              rec_sub,
              allow_cbo=true,
            )
            let comb : Array[@plan.ColMeta] = []
            for c in lsch {
              comb.push(c)
            }
            for c in rsch {
              comb.push(c)
            }
            (jp, comb, c1 + c2 + 1)
          }
          _ => raise @types.PlanError("Unreachable join fallback")
        }
      }
    }
    LJoin(left~, right~, kind~, cond~, ..) => {
      // Non-commutative `Left`, `Semi`, or `Anti` join: optimize both inputs via `DPhyp`
      // and estimate output cardinality with MCV/Histogram containment formulas!
      let (lp, lsch, c1) = lower_dphyp_cbo(left, catalog, stats)
      let (rp, rsch, c2) = lower_dphyp_cbo(right, catalog, stats)
      let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
      for c in lsch {
        schema_map[c.col_id] = c
      }
      for c in rsch {
        schema_map[c.col_id] = c
      }
      let (lkeys_b, rkeys_b, res_b) = extract_equi_join_keys(cond, lsch, rsch)
      let est_rows = @stats.estimate_join_cardinality(
        lp.cost().est_rows,
        rp.cost().est_rows,
        lkeys_b,
        rkeys_b,
        res_b,
        kind,
        stats,
        schema_map,
      )
      let jp = build_hash_or_nl_join(
        lp,
        rp,
        lsch,
        rsch,
        kind,
        cond,
        Some(est_rows),
        rec_sub,
        allow_cbo=true,
      )
      let out_sch : Array[@plan.ColMeta] = if kind == Semi || kind == Anti {
        lsch
      } else {
        combine_join_schemas_kind(lsch, rsch, kind)
      }
      (jp, out_sch, c1 + c2 + 1)
    }
    LAggregate(input~, group_keys~, aggs~, out_cols~) => {
      let (child, c_sch, memo_cnt) = lower_dphyp_cbo(input, catalog, stats)
      let gexprs : Array[@plan.PExpr] = []
      let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
      for c in c_sch {
        schema_map[c.col_id] = c
      }
      let mut est_groups = 1.0
      for gk in group_keys {
        gexprs.push(@plan.compile_pexpr(gk.1, c_sch, rec_sub))
        match gk.1 {
          Col(cid) =>
            est_groups *= @stats.col_ndv_estimate(stats, schema_map, cid)
          _ => est_groups *= 10.0
        }
      }
      let paggs : Array[@plan.PAggSpec] = []
      for ag in aggs {
        let parg : @plan.PExpr? = match ag.arg {
          Some(a) => Some(@plan.compile_pexpr(a, c_sch, rec_sub))
          None => None
        }
        paggs.push({ func: ag.func, distinct: ag.distinct, arg: parg, })
      }
      let cc = child.cost()
      let est_rows = if gexprs.is_empty() {
        1.0
      } else if est_groups < cc.est_rows {
        if est_groups < 1.0 {
          1.0
        } else {
          est_groups
        }
      } else if cc.est_rows < 1.0 {
        1.0
      } else {
        cc.est_rows
      }
      let cost : @plan.PlanCost = {
        est_rows,
        total_cost: cc.total_cost + cc.est_rows * 0.55,
      }
      (
        PHashAggregate(input=child, group_exprs=gexprs, aggs=paggs, cost~),
        out_cols,
        memo_cnt,
      )
    }
    LSort(input~, items~, ..) => {
      let (child, c_sch, memo_cnt) = lower_dphyp_cbo(input, catalog, stats)
      let pitems : Array[@plan.PSortItem] = []
      for it in items {
        pitems.push({
          expr: @plan.compile_pexpr(it.expr, c_sch, rec_sub),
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
      (PSort(input=child, items=pitems, cost~), c_sch, memo_cnt)
    }
    LWindow(input~, specs~, out_cols~) => {
      let (child, c_sch, memo_cnt) = lower_dphyp_cbo(input, catalog, stats)
      let pspecs : Array[@plan.PWindowSpec] = []
      for spec in specs {
        let parg : @plan.PExpr? = match spec.arg {
          Some(a) => Some(@plan.compile_pexpr(a, c_sch, rec_sub))
          None => None
        }
        let ppart : Array[@plan.PExpr] = []
        for p in spec.partition_by {
          ppart.push(@plan.compile_pexpr(p, c_sch, rec_sub))
        }
        let pord : Array[@plan.PSortItem] = []
        for o in spec.order_by {
          pord.push({
            expr: @plan.compile_pexpr(o.expr, c_sch, rec_sub),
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
      (PWindow(input=child, specs=pspecs, cost~), out_cols, memo_cnt)
    }
    LDistinct(input~, ..) => {
      let (child, c_sch, memo_cnt) = lower_dphyp_cbo(input, catalog, stats)
      let cc = child.cost()
      let cost : @plan.PlanCost = {
        est_rows: if cc.est_rows * 0.5 < 1.0 {
          1.0
        } else {
          cc.est_rows * 0.5
        },
        total_cost: cc.total_cost + cc.est_rows * 0.4,
      }
      (PDistinct(input=child, arity=c_sch.length(), cost~), c_sch, memo_cnt)
    }
    LLimit(input~, limit~, offset~, ..) => {
      let (child, c_sch, memo_cnt) = lower_dphyp_cbo(input, catalog, stats)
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
      (PLimit(input=child, limit~, offset~, cost~), c_sch, memo_cnt)
    }
    LSetOp(first~, ops~, out_cols~) => {
      let (fp, fsch, c1) = lower_dphyp_cbo(first, catalog, stats)
      let bphys : Array[(@sql.SetOpKind, @plan.PhysicalPlan)] = []
      let mut total_cost = fp.cost().total_cost
      let mut est_rows = fp.cost().est_rows
      let mut memo_cnt = c1
      for pair in ops {
        let (bp, _, bc) = lower_dphyp_cbo(pair.1, catalog, stats)
        total_cost += bp.cost().total_cost
        est_rows += bp.cost().est_rows
        memo_cnt += bc
        bphys.push((pair.0, bp))
      }
      let cost : @plan.PlanCost = { est_rows, total_cost, }
      (
        PSetOp(first=fp, ops=bphys, arity=out_cols.length(), cost~),
        fsch,
        memo_cnt,
      )
    }
  }
}
