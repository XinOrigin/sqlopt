///|
/// Pure, data-free Whole-Stage Pipeline IR (`HolisticProgram`) compiled at plan time
/// for `O7_HolisticFusion`. Contains zero `Table`, `ColTable`, `ColVec`, `dict_id`, or
/// row snapshots — every catalog table, column vector, and string dictionary is bound live
/// at execution time.

///|
/// Minimum literal `IN`-list length for hash-set probing (`R10-1`).
pub let inlist_hash_threshold : Int32 = 8

///|
#derive(@debug.Debug)
pub(all) enum HPredIR {
  PIntConst(
    base_col~ : Int32,
    slot~ : Int32,
    op~ : @sql.BinOp,
    rhs~ : Int32,
    orig~ : PExpr,
  )
  PFloatConst(
    base_col~ : Int32,
    slot~ : Int32,
    op~ : @sql.BinOp,
    rhs~ : Double,
    orig~ : PExpr,
  )
  PStrEq(base_col~ : Int32, slot~ : Int32, lit~ : String, orig~ : PExpr)
  PStrNe(base_col~ : Int32, slot~ : Int32, lit~ : String, orig~ : PExpr)
  PStrCmp(
    base_col~ : Int32,
    slot~ : Int32,
    op~ : @sql.BinOp,
    lit~ : String,
    orig~ : PExpr,
  )
  PIntColCmp(
    lbase~ : Int32,
    lslot~ : Int32,
    op~ : @sql.BinOp,
    rbase~ : Int32,
    rslot~ : Int32,
    orig~ : PExpr,
  )
  PColIsNull(base_col~ : Int32, slot~ : Int32)
  PColIsNotNull(base_col~ : Int32, slot~ : Int32)
  PAlwaysFalse
  PFallback(expr~ : PExpr)
  PInSet(
    base_col~ : Int32,
    slot~ : Int32,
    values~ : Array[@types.Value],
    negated~ : Bool,
    orig~ : PExpr,
  )
}

///|
#valtype
#derive(@debug.Debug)
pub(all) struct HLeafIR {
  leaf_id : Int32
  table_name : String
  col_indices : FixedArray[Int32]
  preds : Array[HPredIR]
  scan_range : ClusteredScanRange?
  nullable : Bool
  has_fallback_pred : Bool
}

///|
#derive(@debug.Debug)
pub(all) enum HJoinNodeIR {
  HJLeaf(leaf_id~ : Int32, est_rows~ : Double)
  HJJoin(
    kind~ : @sql.JoinKind,
    is_merge_join~ : Bool,
    hj_build_left~ : Bool,
    left~ : HJoinNodeIR,
    right~ : HJoinNodeIR,
    l_key_leaf~ : Int32,
    l_key_base~ : Int32,
    r_key_leaf~ : Int32,
    r_key_base~ : Int32,
    l_est~ : Double,
    r_est~ : Double,
    l_leaf_cnt~ : Int32,
    r_leaf_cnt~ : Int32,
    l_asc_check~ : (Int32, Int32)?,
    r_asc_check~ : (Int32, Int32)?,
    l_leaves~ : FixedArray[Int32],
    r_leaves~ : FixedArray[Int32],
    l_live_leaves~ : FixedArray[Int32],
    r_live_leaves~ : FixedArray[Int32],
    r_can_filter_collapse~ : Bool,
    r_count_only_cols~ : Array[(Int32, Int32)],
  )
}

///|
#derive(@debug.Debug)
pub(all) enum HNumIR {
  HNConst(val~ : Double, is_int~ : Bool)
  HNCol(leaf_id~ : Int32, base_col~ : Int32, leaf_null~ : Bool)
  HNCoalesce(inner~ : HNumIR, default_val~ : @types.Value)
  HNSegEqCase(
    leaf_id~ : Int32,
    base_col~ : Int32,
    leaf_null~ : Bool,
    lit~ : @types.Value,
    then_val~ : Double,
    else_val~ : Double,
    is_int~ : Bool,
  )
  HNNeg(inner~ : HNumIR)
  HNBin(op~ : @sql.BinOp, l~ : HNumIR, r~ : HNumIR)
}

///|
#derive(@debug.Debug)
pub(all) enum HAggIR {
  HACountStarIR
  HACountColIR(leaf_id~ : Int32, base_col~ : Int32, leaf_null~ : Bool)
  HACountExprIR(expr~ : HNumIR)
  HASumIR(expr~ : HNumIR)
  HAAvgIR(expr~ : HNumIR)
  HAMinIR(leaf_id~ : Int32, base_col~ : Int32, leaf_null~ : Bool)
  HAMaxIR(leaf_id~ : Int32, base_col~ : Int32, leaf_null~ : Bool)
}

///|
#derive(@debug.Debug)
pub(all) enum HGroupIR {
  HGScalarIR
  HGOneIR(
    leaf_id~ : Int32,
    base_col~ : Int32,
    leaf_null~ : Bool,
    is_stream~ : Bool,
    max_groups~ : Int32,
  )
  HGTwoIR(
    leaf0~ : Int32,
    base0~ : Int32,
    lnull0~ : Bool,
    leaf1~ : Int32,
    base1~ : Int32,
    lnull1~ : Bool,
  )
}

///|
#derive(@debug.Debug)
pub(all) enum HSortIR {
  HSNone
  HSSingleSlot(slot~ : Int32, asc~ : Bool)
  HSTwoSlots(s0~ : Int32, asc0~ : Bool, s1~ : Int32, asc1~ : Bool)
  HSGeneral(items~ : Array[PSortItem])
}

///|
#derive(@debug.Debug)
pub(all) enum HProjIR {
  HPIdentity
  HPSlots(slots~ : FixedArray[Int32])
  HPGeneral(exprs~ : Array[PExpr])
}

///|
priv struct ProgIdCounter {
  mut next_id : Int32
}

///|
let holistic_prog_id_gen : ProgIdCounter = { next_id: 1, }

///|
fn alloc_holistic_prog_id() -> Int32 {
  let id = holistic_prog_id_gen.next_id
  holistic_prog_id_gen.next_id = (id + 1) & 0x7fffffff
  id
}

///|
#derive(@debug.Debug)
pub(all) struct HolisticProgram {
  prog_id : Int32
  leaves : Array[HLeafIR]
  join_root : HJoinNodeIR
  group_ir : HGroupIR
  aggs : Array[HAggIR]
  agg_live_mask : UInt64
  having : PExpr?
  sort_ir : HSortIR
  proj_ir : HProjIR
  limit : Int32?
  offset : Int32
}

///|
#valtype
priv struct HSlotIR {
  leaf_id : Int32
  base_col : Int32
}

///|
fn pexpr_has_subq_ir(expr : PExpr) -> Bool {
  match expr {
    PLit(_) | PSlot(_) | POuter(_) => false
    PExistsSubq(..) | PInSubq(..) => true
    PUnary(inner, ..) => pexpr_has_subq_ir(inner)
    PBinary(l, r, ..) => pexpr_has_subq_ir(l) || pexpr_has_subq_ir(r)
    PInList(expr=e, list~, ..) => {
      if pexpr_has_subq_ir(e) {
        return true
      }
      for it in list {
        if pexpr_has_subq_ir(it) {
          return true
        }
      }
      false
    }
    PCaseWhen(branches~, else_expr~) => {
      for b in branches {
        if pexpr_has_subq_ir(b.0) || pexpr_has_subq_ir(b.1) {
          return true
        }
      }
      match else_expr {
        Some(el) => pexpr_has_subq_ir(el)
        None => false
      }
    }
    PCoalesce(args) => {
      for a in args {
        if pexpr_has_subq_ir(a) {
          return true
        }
      }
      false
    }
  }
}

///|
fn flip_bin_op_ir(op : @sql.BinOp) -> @sql.BinOp {
  match op {
    Lt => Gt
    Le => Ge
    Gt => Lt
    Ge => Le
    _ => op
  }
}

///|
pub fn inlist_literal_values(list : Array[PExpr]) -> Array[@types.Value]? {
  let vals : Array[@types.Value] = Array(capacity=list.length())
  for item in list {
    match item {
      PLit(v) => vals.push(v)
      _ => return None
    }
  }
  Some(vals)
}

///|
fn compile_pred_ir(expr : PExpr, col_indices : FixedArray[Int32]) -> HPredIR {
  match expr {
    PUnary(op=IsNull, PSlot(s)) if s >= 0 && s < col_indices.length() =>
      PColIsNull(base_col=col_indices[s], slot=s)
    PUnary(op=IsNotNull, PSlot(s)) if s >= 0 && s < col_indices.length() =>
      PColIsNotNull(base_col=col_indices[s], slot=s)
    PBinary(op=Eq | Ne | Lt | Le | Gt | Ge as op, PSlot(s), PLit(v)) if s >= 0 &&
      s < col_indices.length() =>
      compile_slot_lit_ir(col_indices[s], s, op, v, expr)
    PBinary(op=Eq | Ne | Lt | Le | Gt | Ge as op, PLit(v), PSlot(s)) if s >= 0 &&
      s < col_indices.length() =>
      compile_slot_lit_ir(col_indices[s], s, flip_bin_op_ir(op), v, expr)
    PBinary(op=Eq | Ne | Lt | Le | Gt | Ge as op, PSlot(s1), PSlot(s2)) if s1 >=
      0 &&
      s1 < col_indices.length() &&
      s2 >= 0 &&
      s2 < col_indices.length() =>
      PIntColCmp(
        lbase=col_indices[s1],
        lslot=s1,
        op~,
        rbase=col_indices[s2],
        rslot=s2,
        orig=expr,
      )
    PInList(expr=PSlot(s), negated~, list~) if s >= 0 &&
      s < col_indices.length() &&
      list.length() >= inlist_hash_threshold =>
      match inlist_literal_values(list) {
        Some(values) =>
          PInSet(base_col=col_indices[s], slot=s, values~, negated~, orig=expr)
        None => PFallback(expr~)
      }
    _ => PFallback(expr~)
  }
}

///|
fn compile_slot_lit_ir(
  base_col : Int32,
  slot : Int32,
  op : @sql.BinOp,
  val : @types.Value,
  orig : PExpr,
) -> HPredIR {
  match val {
    Null => PAlwaysFalse
    Int(rhs) => PIntConst(base_col~, slot~, op~, rhs~, orig~)
    Float(rhs) => PFloatConst(base_col~, slot~, op~, rhs~, orig~)
    Str(lit) =>
      if op == Eq {
        PStrEq(base_col~, slot~, lit~, orig~)
      } else if op == Ne {
        PStrNe(base_col~, slot~, lit~, orig~)
      } else if op == Lt || op == Le || op == Gt || op == Ge {
        PStrCmp(base_col~, slot~, op~, lit~, orig~)
      } else {
        PFallback(expr=orig)
      }
    Bool(_) => PFallback(expr=orig)
  }
}

///|
fn build_join_ir(
  plan : PhysicalPlan,
  in_nullable : Bool,
  allow_peel_sort : Bool,
  leaves : Array[HLeafIR],
) -> (HJoinNodeIR, Array[HSlotIR], FixedArray[Int32], Int32, Bool)? {
  // Returns (node, out_slots, all_leaves, leaf_cnt, has_left_join)
  match plan {
    PSort(input~, ..) if allow_peel_sort =>
      build_join_ir(input, in_nullable, allow_peel_sort, leaves)
    PSeqScan(table_name~, col_indices~, pushed_preds~, scan_range~, cost~, ..) => {
      if leaves.length() >= 8 {
        return None
      }
      for p in pushed_preds {
        if pexpr_has_subq_ir(p) {
          return None
        }
      }
      let lid = leaves.length()
      let ci_fa = FixedArray::make(col_indices.length(), 0)
      let out_slots : Array[HSlotIR] = Array::make(col_indices.length(), {
        leaf_id: lid,
        base_col: 0,
      })
      for i in 0..<col_indices.length() {
        ci_fa[i] = col_indices[i]
        out_slots[i] = { leaf_id: lid, base_col: col_indices[i], }
      }
      let preds : Array[HPredIR] = []
      let mut has_fb = false
      for p in pushed_preds {
        let pir = compile_pred_ir(p, ci_fa)
        if pir is PFallback(..) {
          has_fb = true
        }
        preds.push(pir)
      }
      leaves.push({
        leaf_id: lid,
        table_name,
        col_indices: ci_fa,
        preds,
        scan_range,
        nullable: in_nullable,
        has_fallback_pred: has_fb,
      })
      Some(
        (
          HJLeaf(leaf_id=lid, est_rows=cost.est_rows),
          out_slots,
          [lid],
          1,
          false,
        ),
      )
    }
    PHashJoin(
      left~,
      right~,
      kind=Inner
      | Left
      | Semi
      | Anti as kind,
      build_left~,
      left_keys=[PSlot(lk_s)],
      right_keys=[PSlot(rk_s)],
      residual=None,
      ..
    ) =>
      build_join_node_ir(
        left, right, kind, false, build_left, lk_s, rk_s, in_nullable, allow_peel_sort,
        leaves,
      )
    PMergeJoin(
      left~,
      right~,
      kind=Inner
      | Left
      | Semi
      | Anti as kind,
      left_keys=[lk_s],
      right_keys=[rk_s],
      key_asc=[true],
      residual=None,
      ..
    ) =>
      build_join_node_ir(
        left, right, kind, true, false, lk_s, rk_s, in_nullable, allow_peel_sort,
        leaves,
      )
    PNestedLoopJoin(
      left~,
      right~,
      kind=Inner
      | Left
      | Semi
      | Anti as kind,
      left_arity~,
      cond=Some(PBinary(op=Eq, PSlot(a), PSlot(b))),
      ..
    ) =>
      if a >= 0 && a < left_arity && b >= left_arity {
        build_join_node_ir(
          left,
          right,
          kind,
          false,
          false,
          a,
          b - left_arity,
          in_nullable,
          allow_peel_sort,
          leaves,
        )
      } else if b >= 0 && b < left_arity && a >= left_arity {
        build_join_node_ir(
          left,
          right,
          kind,
          false,
          false,
          b,
          a - left_arity,
          in_nullable,
          allow_peel_sort,
          leaves,
        )
      } else {
        None
      }
    _ => None
  }
}

///|
fn compute_asc_check_ir(
  node : HJoinNodeIR,
  slots : Array[HSlotIR],
  slot_idx : Int32,
) -> (Int32, Int32)? {
  if slot_idx < 0 || slot_idx >= slots.length() {
    return None
  }
  match node {
    HJLeaf(leaf_id~, ..) => Some((leaf_id, slots[slot_idx].base_col))
    HJJoin(kind=Inner, is_merge_join=false, hj_build_left=true, right~, ..) =>
      if slots[slot_idx].leaf_id == asc_driving_leaf(right) {
        compute_asc_check_ir(right, slots, slot_idx)
      } else {
        None
      }
    HJJoin(kind=Inner, is_merge_join=false, hj_build_left=false, left~, ..)
    | HJJoin(kind=Inner, is_merge_join=true, left~, ..) =>
      if slots[slot_idx].leaf_id == asc_driving_leaf(left) {
        compute_asc_check_ir(left, slots, slot_idx)
      } else {
        None
      }
    _ => None
  }
}

///|
fn asc_driving_leaf(node : HJoinNodeIR) -> Int32 {
  match node {
    HJLeaf(leaf_id~, ..) => leaf_id
    HJJoin(kind=Inner, is_merge_join=false, hj_build_left=true, right~, ..) =>
      asc_driving_leaf(right)
    HJJoin(kind=Inner, is_merge_join=false, hj_build_left=false, left~, ..)
    | HJJoin(kind=Inner, is_merge_join=true, left~, ..) =>
      asc_driving_leaf(left)
    _ => -1
  }
}

///|
fn build_join_node_ir(
  left : PhysicalPlan,
  right : PhysicalPlan,
  kind : @sql.JoinKind,
  is_merge_join : Bool,
  hj_build_left : Bool,
  lk_s : Int32,
  rk_s : Int32,
  in_nullable : Bool,
  allow_peel_sort : Bool,
  leaves : Array[HLeafIR],
) -> (HJoinNodeIR, Array[HSlotIR], FixedArray[Int32], Int32, Bool)? {
  let (lnode, lslots, lleaves, lcnt, l_has_lj) = match
    build_join_ir(left, in_nullable, allow_peel_sort, leaves) {
    Some(x) => x
    None => return None
  }
  let r_null = in_nullable || kind == Left
  let (rnode, rslots, rleaves, rcnt, r_has_lj) = match
    build_join_ir(right, r_null, allow_peel_sort, leaves) {
    Some(x) => x
    None => return None
  }
  if lk_s < 0 || lk_s >= lslots.length() || rk_s < 0 || rk_s >= rslots.length() {
    return None
  }
  let l_key = lslots[lk_s]
  let r_key = rslots[rk_s]
  let l_asc_check = compute_asc_check_ir(lnode, lslots, lk_s)
  let r_asc_check = compute_asc_check_ir(rnode, rslots, rk_s)

  let comb_l = FixedArray::make(lleaves.length() + rleaves.length(), 0)
  for i in 0..<lleaves.length() {
    comb_l[i] = lleaves[i]
  }
  for i in 0..<rleaves.length() {
    comb_l[lleaves.length() + i] = rleaves[i]
  }
  let out_slots : Array[HSlotIR] = if kind == Semi || kind == Anti {
    lslots
  } else {
    let cs : Array[HSlotIR] = []
    for s in lslots {
      cs.push(s)
    }
    for s in rslots {
      cs.push(s)
    }
    cs
  }
  let node = HJJoin(
    kind~,
    is_merge_join~,
    hj_build_left~,
    left=lnode,
    right=rnode,
    l_key_leaf=l_key.leaf_id,
    l_key_base=l_key.base_col,
    r_key_leaf=r_key.leaf_id,
    r_key_base=r_key.base_col,
    l_est=left.cost().est_rows,
    r_est=right.cost().est_rows,
    l_leaf_cnt=lcnt,
    r_leaf_cnt=rcnt,
    l_asc_check~,
    r_asc_check~,
    l_leaves=lleaves,
    r_leaves=rleaves,
    l_live_leaves=[],
    r_live_leaves=[],
    r_can_filter_collapse=kind == Left && !r_has_lj,
    r_count_only_cols=[],
  )
  Some(
    (node, out_slots, comb_l, lcnt + rcnt, l_has_lj || r_has_lj || kind == Left),
  )
}

///|
fn mark_hnum_ir_leaves(expr : HNumIR, mask : UInt64) -> UInt64 {
  match expr {
    HNConst(..) => mask
    HNCol(leaf_id~, ..) | HNSegEqCase(leaf_id~, ..) => mask | (1UL << leaf_id)
    HNCoalesce(inner~, ..) | HNNeg(inner~) => mark_hnum_ir_leaves(inner, mask)
    HNBin(l~, r~, ..) => mark_hnum_ir_leaves(r, mark_hnum_ir_leaves(l, mask))
  }
}

///|
fn compile_hnum_ir(
  expr : PExpr,
  slots : Array[HSlotIR],
  leaves : Array[HLeafIR],
) -> HNumIR? {
  match expr {
    PLit(Int(v)) => Some(HNConst(val=v.to_double(), is_int=true))
    PLit(Float(v)) => Some(HNConst(val=v, is_int=false))
    PSlot(s) if s >= 0 && s < slots.length() => {
      let sr = slots[s]
      Some(
        HNCol(
          leaf_id=sr.leaf_id,
          base_col=sr.base_col,
          leaf_null=leaves[sr.leaf_id].nullable,
        ),
      )
    }
    PCoalesce([inner, PLit(Int(_) | Float(_) as default_val)]) =>
      match compile_hnum_ir(inner, slots, leaves) {
        Some(fi) => Some(HNCoalesce(inner=fi, default_val~))
        None => None
      }
    PCaseWhen(
      branches=[
        (PBinary(op=Eq, PSlot(s), PLit(Str(_) | Int(_) | Bool(_) as lit)), t_lit
        ),
      ]
      | [
        (PBinary(op=Eq, PLit(Str(_) | Int(_) | Bool(_) as lit), PSlot(s)), t_lit
        ),
      ],
      else_expr=Some(e_lit),
    ) if s >= 0 && s < slots.length() => {
      let sr = slots[s]
      match (t_lit, e_lit) {
        (PLit(Int(tv)), PLit(Int(ev))) =>
          Some(
            HNSegEqCase(
              leaf_id=sr.leaf_id,
              base_col=sr.base_col,
              leaf_null=leaves[sr.leaf_id].nullable,
              lit~,
              then_val=tv.to_double(),
              else_val=ev.to_double(),
              is_int=true,
            ),
          )
        (PLit(Int(tv)), PLit(Float(ev))) =>
          Some(
            HNSegEqCase(
              leaf_id=sr.leaf_id,
              base_col=sr.base_col,
              leaf_null=leaves[sr.leaf_id].nullable,
              lit~,
              then_val=tv.to_double(),
              else_val=ev,
              is_int=false,
            ),
          )
        (PLit(Float(tv)), PLit(Int(ev))) =>
          Some(
            HNSegEqCase(
              leaf_id=sr.leaf_id,
              base_col=sr.base_col,
              leaf_null=leaves[sr.leaf_id].nullable,
              lit~,
              then_val=tv,
              else_val=ev.to_double(),
              is_int=false,
            ),
          )
        (PLit(Float(tv)), PLit(Float(ev))) =>
          Some(
            HNSegEqCase(
              leaf_id=sr.leaf_id,
              base_col=sr.base_col,
              leaf_null=leaves[sr.leaf_id].nullable,
              lit~,
              then_val=tv,
              else_val=ev,
              is_int=false,
            ),
          )
        _ => None
      }
    }
    PUnary(op=Neg, inner) =>
      match compile_hnum_ir(inner, slots, leaves) {
        Some(f) => Some(HNNeg(inner=f))
        None => None
      }
    PBinary(op=Add | Sub | Mul as op, l, r) =>
      match
        (compile_hnum_ir(l, slots, leaves), compile_hnum_ir(r, slots, leaves)) {
        (Some(fl), Some(fr)) => Some(HNBin(op~, l=fl, r=fr))
        _ => None
      }
    PBinary(op=Div, l, PLit(Float(d))) if d != 0.0 && !d.is_nan() =>
      match compile_hnum_ir(l, slots, leaves) {
        Some(fl) => Some(HNBin(op=Div, l=fl, r=HNConst(val=d, is_int=false)))
        None => None
      }
    _ => None
  }
}

///|
fn filter_live_leaves_fa(
  all_leaves : FixedArray[Int32],
  live_mask : UInt64,
) -> FixedArray[Int32] {
  let mut cnt = 0
  for lid in all_leaves {
    if ((live_mask >> lid) & 1UL) != 0UL {
      cnt += 1
    }
  }
  if cnt == 0 {
    return []
  }
  if cnt == all_leaves.length() {
    return all_leaves
  }
  let out = FixedArray::make(cnt, 0)
  let mut j = 0
  for lid in all_leaves {
    if ((live_mask >> lid) & 1UL) != 0UL {
      out[j] = lid
      j += 1
    }
  }
  out
}

///|
fn populate_join_liveness_ir(
  node : HJoinNodeIR,
  upstream_full_mask : UInt64,
  upstream_value_mask : UInt64,
  count_cols : Array[(Int32, Int32)],
) -> HJoinNodeIR {
  match node {
    HJLeaf(..) => node
    HJJoin(
      kind~,
      is_merge_join~,
      hj_build_left~,
      left~,
      right~,
      l_key_leaf~,
      l_key_base~,
      r_key_leaf~,
      r_key_base~,
      l_est~,
      r_est~,
      l_leaf_cnt~,
      r_leaf_cnt~,
      l_asc_check~,
      r_asc_check~,
      l_leaves~,
      r_leaves~,
      r_can_filter_collapse~,
      ..
    ) => {
      let l_live = filter_live_leaves_fa(l_leaves, upstream_full_mask)
      let r_live = filter_live_leaves_fa(r_leaves, upstream_full_mask)
      let mut r_value_hit = false
      let r_ccols : Array[(Int32, Int32)] = []
      if kind == Left {
        for lid in r_leaves {
          if ((upstream_value_mask >> lid) & 1UL) != 0UL {
            r_value_hit = true
            break
          }
        }
        if !r_value_hit && r_can_filter_collapse {
          for cc in count_cols {
            let mut in_r = false
            for lid in r_leaves {
              if lid == cc.0 {
                in_r = true
                break
              }
            }
            if in_r {
              r_ccols.push(cc)
            }
          }
        }
      }
      let can_collapse = kind == Left && r_can_filter_collapse && !r_value_hit
      let l_full_child = upstream_full_mask | (1UL << l_key_leaf)
      let r_full_child = if kind == Semi || kind == Anti {
        1UL << r_key_leaf
      } else {
        upstream_full_mask | (1UL << r_key_leaf)
      }
      let l_val_child = upstream_value_mask | (1UL << l_key_leaf)
      let r_val_child = if kind == Semi || kind == Anti {
        1UL << r_key_leaf
      } else {
        upstream_value_mask | (1UL << r_key_leaf)
      }
      let nl = populate_join_liveness_ir(
        left, l_full_child, l_val_child, count_cols,
      )
      let nr = populate_join_liveness_ir(
        right, r_full_child, r_val_child, count_cols,
      )
      HJJoin(
        kind~,
        is_merge_join~,
        hj_build_left~,
        left=nl,
        right=nr,
        l_key_leaf~,
        l_key_base~,
        r_key_leaf~,
        r_key_base~,
        l_est~,
        r_est~,
        l_leaf_cnt~,
        r_leaf_cnt~,
        l_asc_check~,
        r_asc_check~,
        l_leaves~,
        r_leaves~,
        l_live_leaves=l_live,
        r_live_leaves=r_live,
        r_can_filter_collapse=can_collapse,
        r_count_only_cols=r_ccols,
      )
    }
  }
}

///|
/// Compile a data-free `HolisticProgram` from a physical plan once at plan time.
/// Returns `None` for plan shapes outside the push-pipeline envelope (handled cleanly
/// by `execute_latemat_physical`).
pub fn compile_holistic_program(plan : PhysicalPlan) -> HolisticProgram? {
  let mut cur = plan
  let mut top_limit : (Int32?, Int32)? = None
  let mut top_proj : Array[PExpr]? = None
  let mut sort_items : Array[PSortItem]? = None
  let mut having_pred : PExpr? = None

  match cur {
    PLimit(input~, limit~, offset~, ..) => {
      top_limit = Some((limit, offset))
      cur = input
    }
    _ => ()
  }
  match cur {
    PProject(input~, exprs~, ..) => {
      for e in exprs {
        if pexpr_has_subq_ir(e) {
          return None
        }
      }
      top_proj = Some(exprs)
      cur = input
    }
    _ => ()
  }
  if top_limit is None {
    match cur {
      PLimit(input~, limit~, offset~, ..) => {
        top_limit = Some((limit, offset))
        cur = input
      }
      _ => ()
    }
  }
  let mut peeled = true
  while peeled {
    peeled = false
    match cur {
      PSort(input~, items~, ..) if sort_items is None => {
        for it in items {
          if pexpr_has_subq_ir(it.expr) {
            return None
          }
        }
        sort_items = Some(items)
        cur = input
        peeled = true
      }
      PFilter(input~, pred~, ..) if having_pred is None => {
        if pexpr_has_subq_ir(pred) {
          return None
        }
        having_pred = Some(pred)
        cur = input
        peeled = true
      }
      _ => ()
    }
  }

  let (join_tree, group_exprs, agg_specs, is_stream_agg, max_groups_opt) = match
    cur {
    PHashAggregate(input~, group_exprs~, aggs~, ..) =>
      (input, group_exprs, aggs, false, None)
    PStreamAggregate(input~, group_slots~, aggs~, max_groups~, ..) => {
      let ge : Array[PExpr] = []
      for gs in group_slots {
        ge.push(PSlot(gs))
      }
      (input, ge, aggs, true, max_groups)
    }
    _ => return None
  }

  if group_exprs.length() > 2 || agg_specs.length() > 8 {
    return None
  }
  for ag in agg_specs {
    if ag.distinct {
      return None
    }
  }

  let leaves : Array[HLeafIR] = []
  let (raw_join, join_slots, _, _, _) = match
    build_join_ir(join_tree, false, !is_stream_agg, leaves) {
    Some(x) => x
    None => return None
  }

  let mut agg_live_mask = 0UL
  let mut value_live_mask = 0UL
  let count_cols : Array[(Int32, Int32)] = []
  let eff_max_groups = match max_groups_opt {
    Some(mg) if having_pred is None && sort_items is None && mg > 0 => mg
    _ => 0
  }
  let group_ir : HGroupIR = if group_exprs.is_empty() {
    HGScalarIR
  } else if group_exprs.length() == 1 {
    let gs = match group_exprs[0] {
      PSlot(s) if s >= 0 && s < join_slots.length() => s
      _ => return None
    }
    let sr = join_slots[gs]
    agg_live_mask = agg_live_mask | (1UL << sr.leaf_id)
    value_live_mask = value_live_mask | (1UL << sr.leaf_id)
    HGOneIR(
      leaf_id=sr.leaf_id,
      base_col=sr.base_col,
      leaf_null=leaves[sr.leaf_id].nullable,
      is_stream=is_stream_agg,
      max_groups=eff_max_groups,
    )
  } else {
    if is_stream_agg {
      return None
    }
    let (gs0, gs1) = match (group_exprs[0], group_exprs[1]) {
      (PSlot(a), PSlot(b)) if a >= 0 &&
        a < join_slots.length() &&
        b >= 0 &&
        b < join_slots.length() => (a, b)
      _ => return None
    }
    let sr0 = join_slots[gs0]
    let sr1 = join_slots[gs1]
    agg_live_mask = agg_live_mask | (1UL << sr0.leaf_id) | (1UL << sr1.leaf_id)
    value_live_mask = value_live_mask |
      (1UL << sr0.leaf_id) |
      (1UL << sr1.leaf_id)
    HGTwoIR(
      leaf0=sr0.leaf_id,
      base0=sr0.base_col,
      lnull0=leaves[sr0.leaf_id].nullable,
      leaf1=sr1.leaf_id,
      base1=sr1.base_col,
      lnull1=leaves[sr1.leaf_id].nullable,
    )
  }

  let aggs : Array[HAggIR] = []
  for spec in agg_specs {
    match spec.func {
      CountStar => aggs.push(HACountStarIR)
      Count =>
        match spec.arg {
          Some(PSlot(s)) if s >= 0 && s < join_slots.length() => {
            let sr = join_slots[s]
            agg_live_mask = agg_live_mask | (1UL << sr.leaf_id)
            count_cols.push((sr.leaf_id, sr.base_col))
            aggs.push(
              HACountColIR(
                leaf_id=sr.leaf_id,
                base_col=sr.base_col,
                leaf_null=leaves[sr.leaf_id].nullable,
              ),
            )
          }
          Some(e) =>
            match compile_hnum_ir(e, join_slots, leaves) {
              Some(fe) => {
                value_live_mask = mark_hnum_ir_leaves(fe, value_live_mask)
                agg_live_mask = mark_hnum_ir_leaves(fe, agg_live_mask)
                aggs.push(HACountExprIR(expr=fe))
              }
              None => return None
            }
          None => aggs.push(HACountStarIR)
        }
      Sum =>
        match spec.arg {
          Some(e) =>
            match compile_hnum_ir(e, join_slots, leaves) {
              Some(fe) => {
                value_live_mask = mark_hnum_ir_leaves(fe, value_live_mask)
                agg_live_mask = mark_hnum_ir_leaves(fe, agg_live_mask)
                aggs.push(HASumIR(expr=fe))
              }
              None => return None
            }
          None => return None
        }
      Avg =>
        match spec.arg {
          Some(e) =>
            match compile_hnum_ir(e, join_slots, leaves) {
              Some(fe) => {
                value_live_mask = mark_hnum_ir_leaves(fe, value_live_mask)
                agg_live_mask = mark_hnum_ir_leaves(fe, agg_live_mask)
                aggs.push(HAAvgIR(expr=fe))
              }
              None => return None
            }
          None => return None
        }
      Min | Max =>
        match spec.arg {
          Some(PSlot(s)) if s >= 0 && s < join_slots.length() => {
            let sr = join_slots[s]
            agg_live_mask = agg_live_mask | (1UL << sr.leaf_id)
            value_live_mask = value_live_mask | (1UL << sr.leaf_id)
            if spec.func == Min {
              aggs.push(
                HAMinIR(
                  leaf_id=sr.leaf_id,
                  base_col=sr.base_col,
                  leaf_null=leaves[sr.leaf_id].nullable,
                ),
              )
            } else {
              aggs.push(
                HAMaxIR(
                  leaf_id=sr.leaf_id,
                  base_col=sr.base_col,
                  leaf_null=leaves[sr.leaf_id].nullable,
                ),
              )
            }
          }
          _ => return None
        }
    }
  }

  let join_root = populate_join_liveness_ir(
    raw_join, agg_live_mask, value_live_mask, count_cols,
  )
  let agg_arity = group_exprs.length() + aggs.length()
  let sort_ir : HSortIR = match sort_items {
    None => HSNone
    Some(sitems) =>
      if sitems.length() == 1 {
        match sitems[0].expr {
          PSlot(s) if s >= 0 && s < agg_arity =>
            HSSingleSlot(slot=s, asc=sitems[0].asc)
          _ => HSGeneral(items=sitems)
        }
      } else if sitems.length() == 2 {
        match (sitems[0].expr, sitems[1].expr) {
          (PSlot(s0), PSlot(s1)) if s0 >= 0 &&
            s0 < agg_arity &&
            s1 >= 0 &&
            s1 < agg_arity =>
            HSTwoSlots(s0~, asc0=sitems[0].asc, s1~, asc1=sitems[1].asc)
          _ => HSGeneral(items=sitems)
        }
      } else {
        HSGeneral(items=sitems)
      }
  }
  let proj_ir : HProjIR = match top_proj {
    None => HPIdentity
    Some(pexprs) => {
      let pm = pexprs.length()
      let mut is_id = pm == agg_arity
      let mut all_s = true
      for j in 0..<pm {
        match pexprs[j] {
          PSlot(s) if s >= 0 && s < agg_arity => if s != j { is_id = false }
          _ => {
            is_id = false
            all_s = false
          }
        }
      }
      if is_id {
        HPIdentity
      } else if all_s {
        let fa = FixedArray::make(pm, 0)
        for j in 0..<pm {
          match pexprs[j] {
            PSlot(s) => fa[j] = s
            _ => ()
          }
        }
        HPSlots(slots=fa)
      } else {
        HPGeneral(exprs=pexprs)
      }
    }
  }
  let (limit, offset) = match top_limit {
    Some((l, o)) => (l, o)
    None => (None, 0)
  }
  Some({
    prog_id: alloc_holistic_prog_id(),
    leaves,
    join_root,
    group_ir,
    aggs,
    agg_live_mask,
    having: having_pred,
    sort_ir,
    proj_ir,
    limit,
    offset,
  })
}
