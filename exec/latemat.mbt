///|
/// Round 6 (`O6_LateMat`): Selection-Vector Late Materialization, 64-Row Block ZoneMap &
/// Dictionary-Bloom Skipping, Bentley-Yao Exponential Galloping, In-Register Zero-Alloc
/// Numeric Expression Evaluation, Lazy `StrCol` Gathers, and Top-K Bounded Partial Sort.

///|
priv struct SelBatch {
  len : Int32
  sel : FixedArray[Int32]?
  cols : Array[@types.ColVec]
}

///|
priv struct LatematCfg {
  zonemap_csr : Bool
  late_mat : Bool
}

///|
fn finalize_scan_batch(
  sb : SelBatch,
  late_mat : Bool,
  stats : @types.ExecStats,
) -> SelBatch {
  if late_mat {
    sb
  } else {
    match sb.sel {
      Some(_) => {
        let mb = materialize_sel_batch(sb)
        if mb.len > 0 {
          stats.tuples_evaluated += @types.valid_word_count(mb.len)
        }
        { len: mb.len, sel: None, cols: mb.cols, }
      }
      None => sb
    }
  }
}

///|
fn phys_idx(sel : FixedArray[Int32]?, logical_idx : Int32) -> Int32 {
  match sel {
    Some(s) => s[logical_idx]
    None => logical_idx
  }
}

///|
/// Bentley-Yao Exponential Galloping Lower Bound (`O(log delta)` cache-local steps!).
fn gallop_lower_bound_int(
  data : FixedArray[Int32],
  lo_init : Int32,
  hi_init : Int32,
  target : Int32,
) -> Int32 {
  if lo_init >= hi_init || data[lo_init] >= target {
    return lo_init
  }
  let mut prev = lo_init
  let mut step = 1
  let mut cur = lo_init + 1
  while cur < hi_init && data[cur] < target {
    prev = cur
    step = step << 1
    cur = lo_init + step
  }
  let hi_b = if cur < hi_init { cur + 1 } else { hi_init }
  let mut lo = prev + 1
  let mut hi = hi_b
  while lo < hi {
    let mid = lo + ((hi - lo) >> 1)
    if data[mid] >= target {
      hi = mid
    } else {
      lo = mid + 1
    }
  }
  lo
}

///|
fn dead_col_vec() -> @types.ColVec {
  IntCol(data=[], valid=[], has_nulls=true)
}

///|
fn slot_is_live(needed : FixedArray[Bool]?, slot : Int32) -> Bool {
  match needed {
    None => true
    Some(m) => slot >= 0 && slot < m.length() && m[slot]
  }
}

///|
fn physical_arity(plan : @plan.PhysicalPlan) -> Int32 {
  match plan {
    PSingleRow(..) => 0
    PSeqScan(col_indices~, ..) => col_indices.length()
    PFilter(input~, ..)
    | PSort(input~, ..)
    | PLimit(input~, ..)
    | PVectorTier(input~, ..) => physical_arity(input)
    PProject(exprs~, ..) => exprs.length()
    PWindow(input~, specs~, ..) => physical_arity(input) + specs.length()
    PNestedLoopJoin(kind~, left_arity~, right_arity~, ..)
    | PHashJoin(kind~, left_arity~, right_arity~, ..)
    | PMergeJoin(kind~, left_arity~, right_arity~, ..) =>
      if kind == Semi || kind == Anti {
        left_arity
      } else {
        left_arity + right_arity
      }
    PHashAggregate(group_exprs~, aggs~, ..) =>
      group_exprs.length() + aggs.length()
    PStreamAggregate(group_slots~, aggs~, ..) =>
      group_slots.length() + aggs.length()
    PDistinct(arity~, ..) => arity
    PSetOp(arity~, ..) => arity
  }
}

///|
fn mark_pexpr_slots(expr : @plan.PExpr, mask : FixedArray[Bool]) -> Unit {
  match expr {
    PLit(_) | POuter(_) => ()
    PSlot(s) => if s >= 0 && s < mask.length() { mask[s] = true }
    PUnary(inner, ..) => mark_pexpr_slots(inner, mask)
    PBinary(l, r, ..) => {
      mark_pexpr_slots(l, mask)
      mark_pexpr_slots(r, mask)
    }
    PInList(expr=e, list~, ..) => {
      mark_pexpr_slots(e, mask)
      for it in list {
        mark_pexpr_slots(it, mask)
      }
    }
    PCaseWhen(branches~, else_expr~) => {
      for b in branches {
        mark_pexpr_slots(b.0, mask)
        mark_pexpr_slots(b.1, mask)
      }
      match else_expr {
        Some(el) => mark_pexpr_slots(el, mask)
        None => ()
      }
    }
    PCoalesce(args) =>
      for a in args {
        mark_pexpr_slots(a, mask)
      }
    PExistsSubq(outer_bindings~, ..) =>
      for ob in outer_bindings {
        if ob.1 >= 0 && ob.1 < mask.length() {
          mask[ob.1] = true
        }
      }
    PInSubq(expr=e, outer_bindings~, ..) => {
      mark_pexpr_slots(e, mask)
      for ob in outer_bindings {
        if ob.1 >= 0 && ob.1 < mask.length() {
          mask[ob.1] = true
        }
      }
    }
  }
}

///|
fn clone_or_all_needed(
  needed : FixedArray[Bool]?,
  arity : Int32,
) -> FixedArray[Bool] {
  match needed {
    None => FixedArray::make(arity, true)
    Some(m) => {
      let out = FixedArray::make(arity, false)
      let lim = if m.length() < arity { m.length() } else { arity }
      for i in 0..<lim {
        out[i] = m[i]
      }
      out
    }
  }
}

///|
fn gather_join_out_cols(
  l_cols : Array[@types.ColVec],
  r_cols : Array[@types.ColVec],
  ml : FixedArray[Int32],
  mr : FixedArray[Int32],
  mcnt : Int32,
  right_nonnull_idx : Bool,
  needed : FixedArray[Bool]?,
) -> Array[@types.ColVec] {
  let nl = l_cols.length()
  let nr = r_cols.length()
  let dead = dead_col_vec()
  let out_cols = Array::make(nl + nr, dead)
  for s in 0..<nl {
    if slot_is_live(needed, s) {
      out_cols[s] = gather_sel_nonnull(l_cols[s], ml, mcnt)
    }
  }
  if right_nonnull_idx {
    for s in 0..<nr {
      if slot_is_live(needed, nl + s) {
        out_cols[nl + s] = gather_sel_nonnull(r_cols[s], mr, mcnt)
      }
    }
  } else {
    for s in 0..<nr {
      if slot_is_live(needed, nl + s) {
        out_cols[nl + s] = gather_sel_fixed_lazy(r_cols[s], None, mr, mcnt)
      }
    }
  }
  out_cols
}

///|
fn gather_sel_nonnull(
  src : @types.ColVec,
  indices : FixedArray[Int32],
  n : Int32,
) -> @types.ColVec {
  let nwords = @types.valid_word_count(n)
  let empty_str_arr : FixedArray[String] = []
  match src {
    IntCol(data~, valid~, has_nulls~) =>
      if has_nulls && valid.length() == 0 {
        src
      } else if !has_nulls {
        let out_d = FixedArray::make(n, 0)
        for i in 0..<n {
          out_d[i] = data[indices[i]]
        }
        IntCol(
          data=out_d,
          valid=FixedArray::make(nwords, 0xffffffffffffffffUL),
          has_nulls=false,
        )
      } else {
        gather_sel_fixed_lazy(src, None, indices, n)
      }
    FloatCol(data~, has_nulls~, ..) =>
      if !has_nulls {
        let out_d = FixedArray::make(n, 0.0)
        for i in 0..<n {
          out_d[i] = data[indices[i]]
        }
        FloatCol(
          data=out_d,
          valid=FixedArray::make(nwords, 0xffffffffffffffffUL),
          has_nulls=false,
        )
      } else {
        gather_sel_fixed_lazy(src, None, indices, n)
      }
    StrCol(dict_ids~, dict_vals~, dict_lookup~, has_nulls~, ..) =>
      if !has_nulls {
        let out_ids = FixedArray::make(n, -1)
        for i in 0..<n {
          out_ids[i] = dict_ids[indices[i]]
        }
        StrCol(
          data=empty_str_arr,
          dict_ids=out_ids,
          dict_vals~,
          dict_lookup~,
          valid=FixedArray::make(nwords, 0xffffffffffffffffUL),
          has_nulls=false,
        )
      } else {
        gather_sel_fixed_lazy(src, None, indices, n)
      }
    BoolCol(..) => gather_sel_fixed_lazy(src, None, indices, n)
  }
}

///|
fn gather_sel_fixed_lazy(
  src : @types.ColVec,
  src_sel : FixedArray[Int32]?,
  indices : FixedArray[Int32],
  n : Int32,
) -> @types.ColVec {
  let nwords = @types.valid_word_count(n)
  let empty_str_arr : FixedArray[String] = []
  match src {
    IntCol(data~, valid~, has_nulls~) => {
      if has_nulls && valid.length() == 0 {
        return if n == 0 {
          src
        } else {
          IntCol(
            data=FixedArray::make(n, 0),
            valid=FixedArray::make(nwords, 0UL),
            has_nulls=true,
          )
        }
      }
      let out_d = FixedArray::make(n, 0)
      let out_v = FixedArray::make(nwords, 0UL)
      let mut out_nulls = false
      match src_sel {
        None if !has_nulls =>
          for i in 0..<n {
            let si = indices[i]
            if si >= 0 {
              out_d[i] = data[si]
              set_valid_bit(out_v, i)
            } else {
              out_nulls = true
            }
          }
        _ =>
          for i in 0..<n {
            let li = indices[i]
            let si = if li < 0 { -1 } else { phys_idx(src_sel, li) }
            if si >= 0 && (!has_nulls || @types.bitmap_is_valid(valid, si)) {
              out_d[i] = data[si]
              set_valid_bit(out_v, i)
            } else {
              out_nulls = true
            }
          }
      }
      IntCol(data=out_d, valid=out_v, has_nulls=out_nulls)
    }
    FloatCol(data~, valid~, has_nulls~) => {
      let out_d = FixedArray::make(n, 0.0)
      let out_v = FixedArray::make(nwords, 0UL)
      let mut out_nulls = false
      match src_sel {
        None if !has_nulls =>
          for i in 0..<n {
            let si = indices[i]
            if si >= 0 {
              out_d[i] = data[si]
              set_valid_bit(out_v, i)
            } else {
              out_nulls = true
            }
          }
        _ =>
          for i in 0..<n {
            let li = indices[i]
            let si = if li < 0 { -1 } else { phys_idx(src_sel, li) }
            if si >= 0 && (!has_nulls || @types.bitmap_is_valid(valid, si)) {
              out_d[i] = data[si]
              set_valid_bit(out_v, i)
            } else {
              out_nulls = true
            }
          }
      }
      FloatCol(data=out_d, valid=out_v, has_nulls=out_nulls)
    }
    BoolCol(data~, valid~, has_nulls~) => {
      let out_d = FixedArray::make(n, false)
      let out_v = FixedArray::make(nwords, 0UL)
      let mut out_nulls = false
      for i in 0..<n {
        let li = indices[i]
        let si = if li < 0 { -1 } else { phys_idx(src_sel, li) }
        if si >= 0 && (!has_nulls || @types.bitmap_is_valid(valid, si)) {
          out_d[i] = data[si]
          set_valid_bit(out_v, i)
        } else {
          out_nulls = true
        }
      }
      BoolCol(data=out_d, valid=out_v, has_nulls=out_nulls)
    }
    StrCol(dict_ids~, dict_vals~, dict_lookup~, valid~, has_nulls~, ..) => {
      let out_ids = FixedArray::make(n, -1)
      let out_v = FixedArray::make(nwords, 0UL)
      let mut out_nulls = false
      match src_sel {
        None if !has_nulls =>
          for i in 0..<n {
            let si = indices[i]
            if si >= 0 {
              out_ids[i] = dict_ids[si]
              set_valid_bit(out_v, i)
            } else {
              out_nulls = true
            }
          }
        _ =>
          for i in 0..<n {
            let li = indices[i]
            let si = if li < 0 { -1 } else { phys_idx(src_sel, li) }
            if si >= 0 && (!has_nulls || @types.bitmap_is_valid(valid, si)) {
              out_ids[i] = dict_ids[si]
              set_valid_bit(out_v, i)
            } else {
              out_nulls = true
            }
          }
      }
      StrCol(
        data=empty_str_arr,
        dict_ids=out_ids,
        dict_vals~,
        dict_lookup~,
        valid=out_v,
        has_nulls=out_nulls,
      )
    }
  }
}

///|
fn materialize_sel_batch(sb : SelBatch) -> ColBatch {
  match sb.sel {
    None => { len: sb.len, cols: sb.cols, }
    Some(s) => {
      let out_cols : Array[@types.ColVec] = []
      for c in sb.cols {
        out_cols.push(gather_sel_nonnull(c, s, sb.len))
      }
      { len: sb.len, cols: out_cols, }
    }
  }
}

///|
fn sel_batch_to_rows(sb : SelBatch) -> Array[Array[@types.Value]] {
  let n = sb.len
  if n == 0 {
    return []
  }
  let m = sb.cols.length()
  let out : Array[Array[@types.Value]] = Array::make(n, [])
  for r in 0..<n {
    out[r] = Array::make(m, @types.Value::Null)
  }
  match sb.sel {
    None =>
      for c in 0..<m {
        match sb.cols[c] {
          IntCol(data~, valid~, has_nulls~) =>
            if !has_nulls {
              for r in 0..<n {
                out[r][c] = Int(data[r])
              }
            } else if valid.length() > 0 {
              for r in 0..<n {
                if @types.bitmap_is_valid(valid, r) {
                  out[r][c] = Int(data[r])
                }
              }
            }
          FloatCol(data~, valid~, has_nulls~) =>
            if !has_nulls {
              for r in 0..<n {
                out[r][c] = Float(data[r])
              }
            } else {
              for r in 0..<n {
                if @types.bitmap_is_valid(valid, r) {
                  out[r][c] = Float(data[r])
                }
              }
            }
          StrCol(data~, dict_ids~, dict_vals~, valid~, has_nulls~, ..) =>
            if !has_nulls {
              if data.length() >= n {
                for r in 0..<n {
                  out[r][c] = Str(data[r])
                }
              } else {
                for r in 0..<n {
                  out[r][c] = Str(dict_vals[dict_ids[r]])
                }
              }
            } else {
              for r in 0..<n {
                if @types.bitmap_is_valid(valid, r) {
                  out[r][c] = Str(
                    if data.length() > r {
                      data[r]
                    } else {
                      dict_vals[dict_ids[r]]
                    },
                  )
                }
              }
            }
          BoolCol(data~, valid~, has_nulls~) =>
            for r in 0..<n {
              if !has_nulls || @types.bitmap_is_valid(valid, r) {
                out[r][c] = Bool(data[r])
              }
            }
        }
      }
    Some(s) =>
      for c in 0..<m {
        match sb.cols[c] {
          IntCol(data~, valid~, has_nulls~) =>
            if !has_nulls {
              for r in 0..<n {
                out[r][c] = Int(data[s[r]])
              }
            } else if valid.length() > 0 {
              for r in 0..<n {
                let pr = s[r]
                if @types.bitmap_is_valid(valid, pr) {
                  out[r][c] = Int(data[pr])
                }
              }
            }
          FloatCol(data~, valid~, has_nulls~) =>
            if !has_nulls {
              for r in 0..<n {
                out[r][c] = Float(data[s[r]])
              }
            } else {
              for r in 0..<n {
                let pr = s[r]
                if @types.bitmap_is_valid(valid, pr) {
                  out[r][c] = Float(data[pr])
                }
              }
            }
          StrCol(data~, dict_ids~, dict_vals~, valid~, has_nulls~, ..) =>
            if !has_nulls {
              for r in 0..<n {
                let pr = s[r]
                out[r][c] = Str(
                  if data.length() > pr {
                    data[pr]
                  } else {
                    dict_vals[dict_ids[pr]]
                  },
                )
              }
            } else {
              for r in 0..<n {
                let pr = s[r]
                if @types.bitmap_is_valid(valid, pr) {
                  out[r][c] = Str(
                    if data.length() > pr {
                      data[pr]
                    } else {
                      dict_vals[dict_ids[pr]]
                    },
                  )
                }
              }
            }
          BoolCol(data~, valid~, has_nulls~) =>
            for r in 0..<n {
              let pr = s[r]
              if !has_nulls || @types.bitmap_is_valid(valid, pr) {
                out[r][c] = Bool(data[pr])
              }
            }
        }
      }
  }
  out
}

///|
/// Compiled zero-allocation scalar-on-vector numeric expression evaluated directly at
/// physical row index `pr` without allocating temporary `FixedArray[Double]` vectors!
priv enum FusedNumExpr {
  FConst(val~ : Double, is_int~ : Bool)
  FIntCol(
    data~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
  )
  FFloatCol(
    data~ : FixedArray[Double],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
  )
  FAffineMul(
    adata~ : FixedArray[Double],
    avalid~ : FixedArray[UInt64],
    anulls~ : Bool,
    c0~ : Double,
    c1~ : Double,
    bdata~ : FixedArray[Double],
    bvalid~ : FixedArray[UInt64],
    bnulls~ : Bool,
  )
  FCoalesceFloatMul(
    adata~ : FixedArray[Double],
    avalid~ : FixedArray[UInt64],
    anulls~ : Bool,
    def_a~ : Double,
    bdata~ : FixedArray[Double],
    bvalid~ : FixedArray[UInt64],
    bnulls~ : Bool,
  )
  FDictEqCaseInt(
    dict_ids~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    target_did~ : Int32,
    then_v~ : Double,
    else_v~ : Double,
  )
  FCoalesceInt(
    data~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    def_i~ : Double,
  )
  FCoalesceFloat(
    data~ : FixedArray[Double],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    def_f~ : Double,
  )
  FNeg(inner~ : FusedNumExpr, is_int~ : Bool)
  FBin(op~ : @sql.BinOp, l~ : FusedNumExpr, r~ : FusedNumExpr, is_int~ : Bool)
}

///|
fn FusedNumExpr::is_int_type(self : FusedNumExpr) -> Bool {
  match self {
    FConst(is_int~, ..) | FNeg(is_int~, ..) | FBin(is_int~, ..) => is_int
    FIntCol(..) | FDictEqCaseInt(..) | FCoalesceInt(..) => true
    FFloatCol(..)
    | FAffineMul(..)
    | FCoalesceFloatMul(..)
    | FCoalesceFloat(..) => false
  }
}

///|
fn FusedNumExpr::can_be_null(self : FusedNumExpr) -> Bool {
  match self {
    FConst(..) | FDictEqCaseInt(..) | FCoalesceInt(..) | FCoalesceFloat(..) =>
      false
    FIntCol(has_nulls~, ..) | FFloatCol(has_nulls~, ..) => has_nulls
    FAffineMul(anulls~, bnulls~, ..) => anulls || bnulls
    FCoalesceFloatMul(bnulls~, ..) => bnulls
    FNeg(inner~, ..) => inner.can_be_null()
    FBin(l~, r~, ..) => l.can_be_null() || r.can_be_null()
  }
}

///|
fn extract_signed_ffloat_col(
  e : FusedNumExpr,
) -> (FixedArray[Double], FixedArray[UInt64], Bool, Double)? {
  match e {
    FFloatCol(data~, valid~, has_nulls~) => Some((data, valid, has_nulls, 1.0))
    FNeg(inner~, ..) =>
      match extract_signed_ffloat_col(inner) {
        Some((d, v, hn, s)) => Some((d, v, hn, -s))
        None => None
      }
    _ => None
  }
}

///|
fn extract_scaled_ffloat_col(
  e : FusedNumExpr,
) -> (FixedArray[Double], FixedArray[UInt64], Bool, Double)? {
  match extract_signed_ffloat_col(e) {
    Some(x) => Some(x)
    None =>
      match e {
        FBin(op=Mul, l=FConst(val=k, ..), r=sub, ..)
        | FBin(op=Mul, l=sub, r=FConst(val=k, ..), ..) if !k.is_nan() &&
          !k.is_inf() &&
          k != 0.0 =>
          match extract_signed_ffloat_col(sub) {
            Some((d, v, hn, s)) => Some((d, v, hn, k * s))
            None => None
          }
        FNeg(inner~, ..) =>
          match extract_scaled_ffloat_col(inner) {
            Some((d, v, hn, c1)) => Some((d, v, hn, -c1))
            None => None
          }
        _ => None
      }
  }
}

///|
fn extract_affine_ffloat_col(
  e : FusedNumExpr,
) -> (FixedArray[Double], FixedArray[UInt64], Bool, Bool, Double, Double)? {
  match extract_scaled_ffloat_col(e) {
    Some((d, v, hn, c1)) => Some((d, v, hn, false, -0.0, c1))
    None =>
      match e {
        FBin(op=Add, l=FConst(val=c0, ..), r=sub, ..)
        | FBin(op=Add, l=sub, r=FConst(val=c0, ..), ..) if !c0.is_nan() &&
          !c0.is_inf() =>
          match extract_scaled_ffloat_col(sub) {
            Some((d, v, hn, c1)) => Some((d, v, hn, true, c0, c1))
            None => None
          }
        FBin(op=Sub, l=FConst(val=c0, ..), r=sub, ..) if !c0.is_nan() &&
          !c0.is_inf() =>
          match extract_scaled_ffloat_col(sub) {
            Some((d, v, hn, c1)) => Some((d, v, hn, true, c0, -c1))
            None => None
          }
        FBin(op=Sub, l=sub, r=FConst(val=c0, ..), ..) if !c0.is_nan() &&
          !c0.is_inf() =>
          match extract_scaled_ffloat_col(sub) {
            Some((d, v, hn, c1)) => Some((d, v, hn, true, -c0, c1))
            None => None
          }
        FNeg(inner~, ..) =>
          match extract_affine_ffloat_col(inner) {
            Some((d, v, hn, hc0, c0, c1)) =>
              Some((d, v, hn, hc0, if hc0 { -c0 } else { -0.0 }, -c1))
            None => None
          }
        _ => None
      }
  }
}

///|
fn try_fuse_fexpr_mul(fl : FusedNumExpr, fr : FusedNumExpr) -> FusedNumExpr? {
  match (fl, fr) {
    (
      FCoalesceFloat(data=adata, valid=avalid, has_nulls=anulls, def_f=def_a),
      FFloatCol(data=bdata, valid=bvalid, has_nulls=bnulls),
    )
    | (
      FFloatCol(data=bdata, valid=bvalid, has_nulls=bnulls),
      FCoalesceFloat(data=adata, valid=avalid, has_nulls=anulls, def_f=def_a),
    ) =>
      return Some(
        FCoalesceFloatMul(
          adata~,
          avalid~,
          anulls~,
          def_a~,
          bdata~,
          bvalid~,
          bnulls~,
        ),
      )
    _ => ()
  }
  match (extract_signed_ffloat_col(fl), extract_affine_ffloat_col(fr)) {
    (Some((da, va, hna, sa)), Some((db, vb, hnb, hc0, c0, c1))) => {
      let eff_c0 = if !hc0 { -0.0 } else if sa < 0.0 { -c0 } else { c0 }
      let eff_c1 = if sa < 0.0 { -c1 } else { c1 }
      return Some(
        FAffineMul(
          adata=da,
          avalid=va,
          anulls=hna,
          c0=eff_c0,
          c1=eff_c1,
          bdata=db,
          bvalid=vb,
          bnulls=hnb,
        ),
      )
    }
    _ => ()
  }
  match (extract_affine_ffloat_col(fl), extract_signed_ffloat_col(fr)) {
    (Some((db, vb, hnb, hc0, c0, c1)), Some((da, va, hna, sa))) => {
      let eff_c0 = if !hc0 { -0.0 } else if sa < 0.0 { -c0 } else { c0 }
      let eff_c1 = if sa < 0.0 { -c1 } else { c1 }
      Some(
        FAffineMul(
          adata=da,
          avalid=va,
          anulls=hna,
          c0=eff_c0,
          c1=eff_c1,
          bdata=db,
          bvalid=vb,
          bnulls=hnb,
        ),
      )
    }
    _ => None
  }
}

///|
fn compile_fused_num_expr(
  expr : @plan.PExpr,
  cols : Array[@types.ColVec],
) -> FusedNumExpr? {
  match expr {
    PLit(Int(v)) => Some(FConst(val=v.to_double(), is_int=true))
    PLit(Float(v)) => Some(FConst(val=v, is_int=false))
    PSlot(s) =>
      match cols[s] {
        IntCol(data~, valid~, has_nulls~) =>
          Some(FIntCol(data~, valid~, has_nulls~))
        FloatCol(data~, valid~, has_nulls~) =>
          Some(FFloatCol(data~, valid~, has_nulls~))
        _ => None
      }
    PCoalesce([PSlot(s), PLit(Float(def_f))]) =>
      match cols[s] {
        FloatCol(data~, valid~, has_nulls~) =>
          Some(FCoalesceFloat(data~, valid~, has_nulls~, def_f~))
        _ => None
      }
    PCoalesce([PSlot(s), PLit(Int(def_i))]) =>
      match cols[s] {
        IntCol(data~, valid~, has_nulls~) =>
          Some(FCoalesceInt(data~, valid~, has_nulls~, def_i=def_i.to_double()))
        _ => None
      }
    PCaseWhen(
      branches=[(PBinary(op=Eq, PSlot(s), PLit(Str(target))), PLit(Int(t_v)))]
      | [(PBinary(op=Eq, PLit(Str(target)), PSlot(s)), PLit(Int(t_v)))],
      else_expr=Some(PLit(Int(e_v))),
    ) =>
      match cols[s] {
        StrCol(dict_ids~, dict_lookup~, valid~, has_nulls~, ..) => {
          let tid = match dict_lookup.get(target) {
            Some(id) => id
            None => -999
          }
          Some(
            FDictEqCaseInt(
              dict_ids~,
              valid~,
              has_nulls~,
              target_did=tid,
              then_v=t_v.to_double(),
              else_v=e_v.to_double(),
            ),
          )
        }
        _ => None
      }
    PUnary(op=Neg, inner) =>
      match compile_fused_num_expr(inner, cols) {
        Some(f) => Some(FNeg(inner=f, is_int=f.is_int_type()))
        None => None
      }
    PBinary(op=Add | Sub | Mul as op, l, r) =>
      match (compile_fused_num_expr(l, cols), compile_fused_num_expr(r, cols)) {
        (Some(fl), Some(fr)) => {
          if op == Mul {
            match try_fuse_fexpr_mul(fl, fr) {
              Some(af) => return Some(af)
              None => ()
            }
          }
          Some(
            FBin(op~, l=fl, r=fr, is_int=fl.is_int_type() && fr.is_int_type()),
          )
        }
        _ => None
      }
    _ => None
  }
}

///|
fn eval_fused_nonnull(fe : FusedNumExpr, pr : Int32) -> Double {
  match fe {
    FConst(val~, ..) => val
    FIntCol(data~, ..) => data[pr].to_double()
    FFloatCol(data~, ..) => data[pr]
    FAffineMul(adata~, c0~, c1~, bdata~, ..) =>
      adata[pr] * (c0 + c1 * bdata[pr])
    FCoalesceFloatMul(adata~, avalid~, anulls~, def_a~, bdata~, ..) => {
      let av = if !anulls || @types.bitmap_is_valid(avalid, pr) {
        adata[pr]
      } else {
        def_a
      }
      av * bdata[pr]
    }
    FDictEqCaseInt(dict_ids~, valid~, has_nulls~, target_did~, then_v~, else_v~) =>
      if target_did >= 0 &&
        (!has_nulls || @types.bitmap_is_valid(valid, pr)) &&
        dict_ids[pr] == target_did {
        then_v
      } else {
        else_v
      }
    FCoalesceInt(data~, valid~, has_nulls~, def_i~) =>
      if !has_nulls || @types.bitmap_is_valid(valid, pr) {
        data[pr].to_double()
      } else {
        def_i
      }
    FCoalesceFloat(data~, valid~, has_nulls~, def_f~) =>
      if !has_nulls || @types.bitmap_is_valid(valid, pr) {
        data[pr]
      } else {
        def_f
      }
    FNeg(inner~, ..) => -eval_fused_nonnull(inner, pr)
    FBin(op~, l~, r~, ..) => {
      let lv = eval_fused_nonnull(l, pr)
      let rv = eval_fused_nonnull(r, pr)
      match op {
        Add => lv + rv
        Sub => lv - rv
        _ => lv * rv
      }
    }
  }
}

///|
fn eval_fused_checked(fe : FusedNumExpr, pr : Int32) -> (Double, Bool) {
  match fe {
    FConst(val~, ..) => (val, true)
    FIntCol(data~, valid~, has_nulls~) =>
      if has_nulls && !@types.bitmap_is_valid(valid, pr) {
        (0.0, false)
      } else {
        (data[pr].to_double(), true)
      }
    FFloatCol(data~, valid~, has_nulls~) =>
      if has_nulls && !@types.bitmap_is_valid(valid, pr) {
        (0.0, false)
      } else {
        (data[pr], true)
      }
    FAffineMul(adata~, avalid~, anulls~, c0~, c1~, bdata~, bvalid~, bnulls~) =>
      if (anulls && !@types.bitmap_is_valid(avalid, pr)) ||
        (bnulls && !@types.bitmap_is_valid(bvalid, pr)) {
        (0.0, false)
      } else {
        (adata[pr] * (c0 + c1 * bdata[pr]), true)
      }
    FCoalesceFloatMul(
      adata~,
      avalid~,
      anulls~,
      def_a~,
      bdata~,
      bvalid~,
      bnulls~,
    ) =>
      if bnulls && !@types.bitmap_is_valid(bvalid, pr) {
        (0.0, false)
      } else {
        let av = if !anulls || @types.bitmap_is_valid(avalid, pr) {
          adata[pr]
        } else {
          def_a
        }
        (av * bdata[pr], true)
      }
    FDictEqCaseInt(..) | FCoalesceInt(..) | FCoalesceFloat(..) =>
      (eval_fused_nonnull(fe, pr), true)
    FNeg(inner~, ..) => {
      let (v, ok) = eval_fused_checked(inner, pr)
      (-v, ok)
    }
    FBin(op~, l~, r~, ..) => {
      let (lv, lok) = eval_fused_checked(l, pr)
      if !lok {
        return (0.0, false)
      }
      let (rv, rok) = eval_fused_checked(r, pr)
      if !rok {
        return (0.0, false)
      }
      let res = match op {
        Add => lv + rv
        Sub => lv - rv
        _ => lv * rv
      }
      (res, true)
    }
  }
}

///|
/// Evaluate 64-row ZoneMap / StrDictBloom block status for `fp` on word `w`:
/// `-1` => entire 64-row word rejected, `+1` => all valid rows in word accepted, `0` => straddling.
fn check_word_synopsis(
  fp : FastColPred,
  proj_syns : Array[@types.ColSynopsis],
  w : Int32,
  enable_zm : Bool,
) -> Int32 {
  if !enable_zm {
    return 0
  }
  match fp {
    AlwaysFalse => -1
    IntCmpConst(slot~, op~, rhs~) =>
      match proj_syns[slot] {
        IntZoneMap(min_w~, max_w~, non_empty_w~) => {
          if !non_empty_w[w] {
            return -1
          }
          let op_code = match op {
            Eq => 0
            Ne => 1
            Lt => 2
            Le => 3
            Gt => 4
            Ge => 5
            _ => return 0
          }
          @verified.zonemap_int_classify(op_code, min_w[w], max_w[w], rhs)
        }
        _ => 0
      }
    FloatCmpConst(slot~, op~, rhs~) =>
      match proj_syns[slot] {
        FloatZoneMap(min_w~, max_w~, non_empty_w~, has_nan_w~) => {
          if !non_empty_w[w] {
            return -1
          }
          if has_nan_w[w] || rhs.is_nan() {
            return 0
          }
          let mn = min_w[w]
          let mx = max_w[w]
          match op {
            Eq =>
              if rhs < mn || rhs > mx {
                -1
              } else if mn == rhs && mx == rhs {
                1
              } else {
                0
              }
            Ne =>
              if mn == rhs && mx == rhs {
                -1
              } else if rhs < mn || rhs > mx {
                1
              } else {
                0
              }
            Lt => if mn >= rhs { -1 } else if mx < rhs { 1 } else { 0 }
            Le => if mn > rhs { -1 } else if mx <= rhs { 1 } else { 0 }
            Gt => if mx <= rhs { -1 } else if mn > rhs { 1 } else { 0 }
            Ge => if mx < rhs { -1 } else if mn >= rhs { 1 } else { 0 }
            _ => 0
          }
        }
        _ => 0
      }
    StrEqDict(slot~, dict_id~) =>
      match proj_syns[slot] {
        StrDictBloom(bloom_w~, single_did_w~) => {
          let bit = 1UL << (dict_id & 63)
          if (bloom_w[w] & bit) == 0UL {
            -1
          } else if single_did_w[w] == dict_id {
            1
          } else {
            0
          }
        }
        _ => 0
      }
    StrNeDict(slot~, dict_id~) =>
      match proj_syns[slot] {
        StrDictBloom(bloom_w~, single_did_w~) => {
          let sdid = single_did_w[w]
          if sdid == -2 || sdid == dict_id {
            -1
          } else if (bloom_w[w] & (1UL << (dict_id & 63))) == 0UL {
            1
          } else {
            0
          }
        }
        _ => 0
      }
    _ => 0
  }
}

///|
fn compute_csr_scan_bounds(
  tbl : @types.Table,
  ct : @types.ColTable,
  scan_range : @plan.ClusteredScanRange?,
  enable_csr : Bool,
) -> (Int32, Int32) {
  if !enable_csr {
    return compute_col_scan_bounds(tbl, ct, scan_range)
  }
  match scan_range {
    Some(sr) =>
      if sr.base_col < 0 ||
        sr.base_col >= ct.sorted_asc.length() ||
        !ct.sorted_asc[sr.base_col] {
        return (0, ct.nrows)
      }
    None => return (0, ct.nrows)
  }
  match (scan_range, ct.csr) {
    (Some(sr), Some(csr)) if sr.base_col == csr.col_idx => {
      let mut s = 0
      let mut e = ct.nrows
      let min64 = csr.min_key.to_int64()
      let max64 = csr.max_key.to_int64()
      match sr.lo {
        Some((Int(lv), inc)) => {
          let eff_k = if inc { lv.to_int64() } else { lv.to_int64() + 1L }
          if eff_k > max64 {
            return (ct.nrows, ct.nrows)
          } else if eff_k > min64 {
            s = csr.offsets[(eff_k - min64).to_int()]
          }
        }
        Some(_) => return compute_col_scan_bounds(tbl, ct, scan_range)
        None => ()
      }
      match sr.hi {
        Some((Int(hv), inc)) => {
          let eff_k = if inc { hv.to_int64() } else { hv.to_int64() - 1L }
          if eff_k < min64 {
            return (s, s)
          } else if eff_k < max64 {
            e = csr.offsets[(eff_k - min64).to_int() + 1]
          }
        }
        Some(_) => return compute_col_scan_bounds(tbl, ct, scan_range)
        None => ()
      }
      let e_clamped = @verified.csr_scan_clamp_end(s, e, ct.nrows)
      (s, e_clamped)
    }
    _ => compute_col_scan_bounds(tbl, ct, scan_range)
  }
}

///|
fn exec_latemat_scan_range(
  cfg : LatematCfg,
  tbl : @types.Table,
  ct : @types.ColTable,
  col_indices : Array[Int32],
  pushed_preds : Array[@plan.PExpr],
  start_idx : Int32,
  end_idx : Int32,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> SelBatch raise @types.SqlOptError {
  let ncols = col_indices.length()
  let proj_cols : Array[@types.ColVec] = []
  let proj_syns : Array[@types.ColSynopsis] = []
  let col_types : Array[@types.DataType] = Array(capacity=ncols)
  for ci in col_indices {
    proj_cols.push(ct.cols[ci])
    proj_syns.push(ct.synopses[ci])
    col_types.push(tbl.columns[ci].col_type)
  }
  if start_idx >= end_idx {
    return { len: 0, sel: Some([]), cols: proj_cols, }
  }
  if pushed_preds.is_empty() {
    if start_idx == 0 && end_idx == ct.nrows {
      let nw = @types.valid_word_count(ct.nrows)
      stats.rows_scanned += nw
      stats.logical_rows_scanned += ct.nrows
      if !cfg.late_mat {
        stats.tuples_evaluated += nw
      }
      return { len: ct.nrows, sel: None, cols: proj_cols, }
    } else {
      let span = end_idx - start_idx
      let sel_arr = FixedArray::make(span, 0)
      for i in 0..<span {
        sel_arr[i] = start_idx + i
      }
      stats.rows_scanned += @types.valid_word_count(span)
      stats.logical_rows_scanned += span
      return finalize_scan_batch(
        { len: span, sel: Some(sel_arr), cols: proj_cols, },
        cfg.late_mat,
        stats,
      )
    }
  }

  let fast_preds : Array[FastColPred] = []
  for p in pushed_preds {
    let fp = compile_fast_col_pred(p, proj_cols, col_types=Some(col_types))
    if fp is AlwaysFalse {
      return { len: 0, sel: Some([]), cols: proj_cols, }
    }
    fast_preds.push(fp)
  }

  // Fast Direct-Loop Path for Single-Predicate Scans (avoids SWAR bit-pack + bit-unpack double loop!):
  if fast_preds.length() == 1 {
    let fp0 = fast_preds[0]
    match fp0 {
      StrEqDict(slot~, dict_id~) =>
        match proj_cols[slot] {
          StrCol(dict_ids~, valid~, has_nulls~, ..) => {
            let sel_buf = FixedArray::make(end_idx - start_idx, 0)
            let mut sel_cnt = 0
            let mut base = start_idx >> 6 << 6
            while base < end_idx {
              let w = base >> 6
              let z = check_word_synopsis(fp0, proj_syns, w, cfg.zonemap_csr)
              if z < 0 {
                base += 64
                continue
              }
              stats.rows_scanned += 1
              if !cfg.zonemap_csr {
                stats.predicate_evals += 1
              }
              let b_lo = if start_idx > base { start_idx } else { base }
              let b_hi = if end_idx < base + 64 { end_idx } else { base + 64 }
              stats.logical_rows_scanned += b_hi - b_lo
              if z > 0 && !has_nulls {
                for r in b_lo..<b_hi {
                  sel_buf[sel_cnt] = r
                  sel_cnt += 1
                }
              } else if !has_nulls {
                for r in b_lo..<b_hi {
                  if dict_ids[r] == dict_id {
                    sel_buf[sel_cnt] = r
                    sel_cnt += 1
                  }
                }
              } else {
                for r in b_lo..<b_hi {
                  if @types.bitmap_is_valid(valid, r) && dict_ids[r] == dict_id {
                    sel_buf[sel_cnt] = r
                    sel_cnt += 1
                  }
                }
              }
              base += 64
            }
            return finalize_scan_batch(
              { len: sel_cnt, sel: Some(sel_buf), cols: proj_cols, },
              cfg.late_mat,
              stats,
            )
          }
          _ => ()
        }
      IntCmpConst(slot~, op~, rhs~) =>
        match proj_cols[slot] {
          IntCol(data~, valid~, has_nulls~) => {
            let sel_buf = FixedArray::make(end_idx - start_idx, 0)
            let mut sel_cnt = 0
            let mut base = start_idx >> 6 << 6
            while base < end_idx {
              let w = base >> 6
              let z = check_word_synopsis(fp0, proj_syns, w, cfg.zonemap_csr)
              if z < 0 {
                base += 64
                continue
              }
              stats.rows_scanned += 1
              if !cfg.zonemap_csr {
                stats.predicate_evals += 1
              }
              let b_lo = if start_idx > base { start_idx } else { base }
              let b_hi = if end_idx < base + 64 { end_idx } else { base + 64 }
              stats.logical_rows_scanned += b_hi - b_lo
              if z > 0 && !has_nulls {
                for r in b_lo..<b_hi {
                  sel_buf[sel_cnt] = r
                  sel_cnt += 1
                }
              } else if !has_nulls {
                for r in b_lo..<b_hi {
                  if eval_int_cmp(op, data[r], rhs) {
                    sel_buf[sel_cnt] = r
                    sel_cnt += 1
                  }
                }
              } else {
                for r in b_lo..<b_hi {
                  if @types.bitmap_is_valid(valid, r) &&
                    eval_int_cmp(op, data[r], rhs) {
                    sel_buf[sel_cnt] = r
                    sel_cnt += 1
                  }
                }
              }
              base += 64
            }
            return finalize_scan_batch(
              { len: sel_cnt, sel: Some(sel_buf), cols: proj_cols, },
              cfg.late_mat,
              stats,
            )
          }
          _ => ()
        }
      FloatCmpConst(slot~, op~, rhs~) =>
        match proj_cols[slot] {
          FloatCol(data~, valid~, has_nulls~) => {
            let sel_buf = FixedArray::make(end_idx - start_idx, 0)
            let mut sel_cnt = 0
            let mut base = start_idx >> 6 << 6
            while base < end_idx {
              let w = base >> 6
              let z = check_word_synopsis(fp0, proj_syns, w, cfg.zonemap_csr)
              if z < 0 {
                base += 64
                continue
              }
              stats.rows_scanned += 1
              if !cfg.zonemap_csr {
                stats.predicate_evals += 1
              }
              let b_lo = if start_idx > base { start_idx } else { base }
              let b_hi = if end_idx < base + 64 { end_idx } else { base + 64 }
              stats.logical_rows_scanned += b_hi - b_lo
              if z > 0 && !has_nulls {
                for r in b_lo..<b_hi {
                  sel_buf[sel_cnt] = r
                  sel_cnt += 1
                }
              } else if !has_nulls {
                for r in b_lo..<b_hi {
                  if eval_float_cmp(op, data[r], rhs) {
                    sel_buf[sel_cnt] = r
                    sel_cnt += 1
                  }
                }
              } else {
                for r in b_lo..<b_hi {
                  if @types.bitmap_is_valid(valid, r) &&
                    eval_float_cmp(op, data[r], rhs) {
                    sel_buf[sel_cnt] = r
                    sel_cnt += 1
                  }
                }
              }
              base += 64
            }
            return finalize_scan_batch(
              { len: sel_cnt, sel: Some(sel_buf), cols: proj_cols, },
              cfg.late_mat,
              stats,
            )
          }
          _ => ()
        }
      InSet(slot~, set~, has_unknown~, negated~) => {
        let sel_buf = FixedArray::make(end_idx - start_idx, 0)
        let sel_cnt = in_set_scan_direct(
          set,
          has_unknown,
          negated,
          proj_cols[slot],
          start_idx,
          end_idx,
          cfg.zonemap_csr,
          sel_buf,
          stats,
        )
        return finalize_scan_batch(
          { len: sel_cnt, sel: Some(sel_buf), cols: proj_cols, },
          cfg.late_mat,
          stats,
        )
      }
      ColIsNull(slot~) | ColIsNotNull(slot~) => {
        let want_null = fp0 is ColIsNull(..)
        match proj_cols[slot] {
          IntCol(valid~, has_nulls~, ..)
          | FloatCol(valid~, has_nulls~, ..)
          | BoolCol(valid~, has_nulls~, ..)
          | StrCol(valid~, has_nulls~, ..) => {
            if !has_nulls && want_null {
              return { len: 0, sel: Some([]), cols: proj_cols, }
            }
            if !has_nulls {
              let span = end_idx - start_idx
              let matched = @verified.is_null_probe_complement(0, span)
              stats.rows_scanned += @types.valid_word_count(span)
              stats.logical_rows_scanned += span
              if start_idx == 0 && end_idx == ct.nrows {
                if !cfg.late_mat {
                  stats.tuples_evaluated += @types.valid_word_count(ct.nrows)
                }
                return { len: matched, sel: None, cols: proj_cols, }
              }
              let sel_arr = FixedArray::make(matched, 0)
              for i in 0..<matched {
                sel_arr[i] = start_idx + i
              }
              return finalize_scan_batch(
                { len: matched, sel: Some(sel_arr), cols: proj_cols, },
                cfg.late_mat,
                stats,
              )
            }
            let (rows, words, matched) = collect_null_rows(
              valid,
              has_nulls,
              ct.nrows,
              start_idx,
              end_idx,
              want_null,
            )
            stats.rows_scanned += words
            stats.logical_rows_scanned += matched
            return finalize_scan_batch(
              { len: matched, sel: Some(rows), cols: proj_cols, },
              cfg.late_mat,
              stats,
            )
          }
        }
      }
      _ => ()
    }
  } else if fast_preds.length() == 2 {
    match (fast_preds[0], fast_preds[1]) {
      (
        IntCmpConst(slot=s0_p, op=op0, rhs=rhs0),
        IntCmpConst(slot=s1_p, op=op1, rhs=rhs1),
      ) =>
        match (proj_cols[s0_p], proj_cols[s1_p]) {
          (
            IntCol(data=d0, valid=v0, has_nulls=n0),
            IntCol(data=d1, valid=v1, has_nulls=n1),
          ) => {
            let sel_buf = FixedArray::make(end_idx - start_idx, 0)
            let mut sel_cnt = 0
            let mut base = start_idx >> 6 << 6
            while base < end_idx {
              let w = base >> 6
              let z0 = check_word_synopsis(
                fast_preds[0],
                proj_syns,
                w,
                cfg.zonemap_csr,
              )
              if z0 < 0 {
                base += 64
                continue
              }
              let z1 = check_word_synopsis(
                fast_preds[1],
                proj_syns,
                w,
                cfg.zonemap_csr,
              )
              if z1 < 0 {
                base += 64
                continue
              }
              stats.rows_scanned += 1
              if !cfg.zonemap_csr {
                stats.predicate_evals += 2
              }
              let b_lo = if start_idx > base { start_idx } else { base }
              let b_hi = if end_idx < base + 64 { end_idx } else { base + 64 }
              stats.logical_rows_scanned += b_hi - b_lo
              if z0 > 0 && z1 > 0 && !n0 && !n1 {
                for r in b_lo..<b_hi {
                  sel_buf[sel_cnt] = r
                  sel_cnt += 1
                }
              } else if !n0 && !n1 {
                for r in b_lo..<b_hi {
                  if eval_int_cmp(op0, d0[r], rhs0) &&
                    eval_int_cmp(op1, d1[r], rhs1) {
                    sel_buf[sel_cnt] = r
                    sel_cnt += 1
                  }
                }
              } else {
                for r in b_lo..<b_hi {
                  if (!n0 || @types.bitmap_is_valid(v0, r)) &&
                    (!n1 || @types.bitmap_is_valid(v1, r)) &&
                    eval_int_cmp(op0, d0[r], rhs0) &&
                    eval_int_cmp(op1, d1[r], rhs1) {
                    sel_buf[sel_cnt] = r
                    sel_cnt += 1
                  }
                }
              }
              base += 64
            }
            return finalize_scan_batch(
              { len: sel_cnt, sel: Some(sel_buf), cols: proj_cols, },
              cfg.late_mat,
              stats,
            )
          }
          _ => ()
        }
      _ => ()
    }
  }

  let sel_buf = FixedArray::make(end_idx - start_idx, 0)
  let mut sel_cnt = 0
  let mut base = start_idx >> 6 << 6
  while base < end_idx {
    let w = base >> 6
    let mut block_rejected = false
    for fp in fast_preds {
      if check_fast_pred_synopsis(fp, proj_cols, proj_syns, w, cfg.zonemap_csr) <
        0 {
        block_rejected = true
        break
      }
    }
    if block_rejected {
      base += 64
      continue
    }

    stats.rows_scanned += 1
    let lo_bit = if start_idx > base { start_idx - base } else { 0 }
    let hi_bit = @verified.swar_word_bit_range(base, start_idx, end_idx)
    stats.logical_rows_scanned += hi_bit - lo_bit
    let mut mask : UInt64 = if lo_bit == 0 && hi_bit == 64 {
      0xffffffffffffffffUL
    } else {
      let hi_m = if hi_bit >= 64 {
        0xffffffffffffffffUL
      } else {
        (1UL << hi_bit) - 1UL
      }
      hi_m ^ ((1UL << lo_bit) - 1UL)
    }

    for fp in fast_preds {
      if mask == 0UL {
        break
      }
      let zstat = check_fast_pred_synopsis(
        fp,
        proj_cols,
        proj_syns,
        w,
        cfg.zonemap_csr,
      )
      if zstat < 0 {
        mask = 0UL
        break
      } else if zstat > 0 {
        match fp {
          IntCmpConst(slot~, ..)
          | FloatCmpConst(slot~, ..)
          | StrEqDict(slot~, ..)
          | StrNeDict(slot~, ..) =>
            match proj_cols[slot] {
              IntCol(valid~, has_nulls~, ..)
              | FloatCol(valid~, has_nulls~, ..)
              | BoolCol(valid~, has_nulls~, ..)
              | StrCol(valid~, has_nulls~, ..) =>
                if has_nulls {
                  mask = mask & valid[w]
                }
            }
          _ => ()
        }
        continue
      }

      stats.predicate_evals += 1
      match fp {
        AlwaysFalse => mask = 0UL
        ColIsNull(slot~) =>
          match proj_cols[slot] {
            IntCol(valid~, has_nulls~, ..)
            | FloatCol(valid~, has_nulls~, ..)
            | BoolCol(valid~, has_nulls~, ..)
            | StrCol(valid~, has_nulls~, ..) =>
              mask = mask & null_word_bits(valid, has_nulls, w, true)
          }
        ColIsNotNull(slot~) =>
          match proj_cols[slot] {
            IntCol(valid~, has_nulls~, ..)
            | FloatCol(valid~, has_nulls~, ..)
            | BoolCol(valid~, has_nulls~, ..)
            | StrCol(valid~, has_nulls~, ..) =>
              mask = mask & null_word_bits(valid, has_nulls, w, false)
          }
        StrEqDict(slot~, dict_id~) =>
          match proj_cols[slot] {
            StrCol(dict_ids~, valid~, has_nulls~, ..) => {
              if has_nulls {
                mask = mask & valid[w]
              }
              let mut rem = mask
              let mut nm = 0UL
              while rem != 0UL {
                let b = rem.ctz()
                if dict_ids[base + b] == dict_id {
                  nm = nm | (1UL << b)
                }
                rem = rem & (rem - 1UL)
              }
              mask = nm
            }
            _ => ()
          }
        StrNeDict(slot~, dict_id~) =>
          match proj_cols[slot] {
            StrCol(dict_ids~, valid~, has_nulls~, ..) => {
              if has_nulls {
                mask = mask & valid[w]
              }
              let mut rem = mask
              let mut nm = 0UL
              while rem != 0UL {
                let b = rem.ctz()
                if dict_ids[base + b] != dict_id {
                  nm = nm | (1UL << b)
                }
                rem = rem & (rem - 1UL)
              }
              mask = nm
            }
            _ => ()
          }
        IntCmpConst(slot~, op~, rhs~) =>
          match proj_cols[slot] {
            IntCol(data~, valid~, has_nulls~) => {
              if has_nulls {
                mask = mask & valid[w]
              }
              let mut rem = mask
              let mut nm = 0UL
              while rem != 0UL {
                let b = rem.ctz()
                if eval_int_cmp(op, data[base + b], rhs) {
                  nm = nm | (1UL << b)
                }
                rem = rem & (rem - 1UL)
              }
              mask = nm
            }
            _ => ()
          }
        FloatCmpConst(slot~, op~, rhs~) =>
          match proj_cols[slot] {
            FloatCol(data~, valid~, has_nulls~) => {
              if has_nulls {
                mask = mask & valid[w]
              }
              let mut rem = mask
              let mut nm = 0UL
              while rem != 0UL {
                let b = rem.ctz()
                if eval_float_cmp(op, data[base + b], rhs) {
                  nm = nm | (1UL << b)
                }
                rem = rem & (rem - 1UL)
              }
              mask = nm
            }
            _ => ()
          }
        IntCmpCol(lslot~, op~, rslot~) =>
          match (proj_cols[lslot], proj_cols[rslot]) {
            (
              IntCol(data=dl, valid=vl, has_nulls=nl),
              IntCol(data=dr, valid=vr, has_nulls=nr),
            ) => {
              if nl {
                mask = mask & vl[w]
              }
              if nr {
                mask = mask & vr[w]
              }
              let mut rem = mask
              let mut nm = 0UL
              while rem != 0UL {
                let b = rem.ctz()
                if eval_int_cmp(op, dl[base + b], dr[base + b]) {
                  nm = nm | (1UL << b)
                }
                rem = rem & (rem - 1UL)
              }
              mask = nm
            }
            _ => ()
          }
        InSet(slot~, set~, has_unknown~, negated~) =>
          mask = in_set_word_mask(
            set,
            has_unknown,
            negated,
            proj_cols[slot],
            base,
            mask,
          )
        Fallback(pe) => {
          let empty_env : Map[@plan.ColId, @types.Value] = Map([])
          let mut rem = mask
          let mut nm = 0UL
          while rem != 0UL {
            let b = rem.ctz()
            let r_idx = base + b
            let src_r = tbl.rows[r_idx]
            let prow = Array::make(ncols, @types.Value::Null)
            for k in 0..<ncols {
              prow[k] = src_r[col_indices[k]]
            }
            if eval_predicate(pe, prow, empty_env, catalog, stats) {
              nm = nm | (1UL << b)
            }
            rem = rem & (rem - 1UL)
          }
          mask = nm
        }
      }
    }

    if mask != 0UL {
      let mut rem = mask
      while rem != 0UL {
        let b = rem.ctz()
        sel_buf[sel_cnt] = base + b
        sel_cnt += 1
        rem = rem & (rem - 1UL)
      }
    }
    base += 64
  }
  finalize_scan_batch(
    { len: sel_cnt, sel: Some(sel_buf), cols: proj_cols, },
    cfg.late_mat,
    stats,
  )
}

///|
fn exec_latemat_probe_int(
  cfg : LatematCfg,
  tbl : @types.Table,
  ct : @types.ColTable,
  col_indices : Array[Int32],
  pushed_preds : Array[@plan.PExpr],
  scan_range : @plan.ClusteredScanRange?,
  key_slot : Int32,
  build_col : @types.ColVec,
  build_sel : FixedArray[Int32]?,
  build_len : Int32,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> SelBatch raise @types.SqlOptError {
  let base_key_col = col_indices[key_slot]
  let proj_cols : Array[@types.ColVec] = []
  let proj_syns : Array[@types.ColSynopsis] = []
  let col_types : Array[@types.DataType] = Array(capacity=col_indices.length())
  for ci in col_indices {
    proj_cols.push(ct.cols[ci])
    proj_syns.push(ct.synopses[ci])
    col_types.push(tbl.columns[ci].col_type)
  }
  let (s0, e0) = compute_csr_scan_bounds(tbl, ct, scan_range, cfg.zonemap_csr)
  if build_len == 0 || s0 >= e0 {
    return { len: 0, sel: Some([]), cols: proj_cols, }
  }
  let (bdata, bvalid, bnulls) = match build_col {
    IntCol(data~, valid~, has_nulls~) => (data, valid, has_nulls)
    _ =>
      return exec_latemat_scan_range(
        cfg, tbl, ct, col_indices, pushed_preds, s0, e0, catalog, stats,
      )
  }

  let mut min_k = 0x7fffffff
  let mut max_k = -0x7fffffff - 1
  let mut bloom = 0UL
  let valid_bkeys : Array[Int32] = []
  for i in 0..<build_len {
    let bi = phys_idx(build_sel, i)
    if !bnulls || @types.bitmap_is_valid(bvalid, bi) {
      let kv = bdata[bi]
      if kv < min_k {
        min_k = kv
      }
      if kv > max_k {
        max_k = kv
      }
      bloom = bloom | int_bloom_bit(kv)
      valid_bkeys.push(kv)
    }
  }
  if valid_bkeys.is_empty() {
    return { len: 0, sel: Some([]), cols: proj_cols, }
  }

  let fast_preds : Array[FastColPred] = []
  for p in pushed_preds {
    let fp = compile_fast_col_pred(p, proj_cols, col_types=Some(col_types))
    if fp is AlwaysFalse {
      return { len: 0, sel: Some([]), cols: proj_cols, }
    }
    fast_preds.push(fp)
  }
  let ncols = col_indices.length()

  // Fast $O(1)$ CSR Offset Directory Probe (zero sort, zero binary search!):
  match (if cfg.zonemap_csr { ct.csr } else { None }) {
    Some(csr) if csr.col_idx == base_key_col &&
      valid_bkeys.length() * 2 < e0 - s0 => {
      valid_bkeys.sort()
      let c_span = csr.max_key - csr.min_key + 1
      let seen_words = FixedArray::make(@types.valid_word_count(c_span), 0UL)
      let sel_buf = FixedArray::make(e0 - s0, 0)
      let mut sel_cnt = 0
      for bk in valid_bkeys {
        if bk < csr.min_key || bk > csr.max_key {
          continue
        }
        let kd = bk - csr.min_key
        let sw = kd >> 6
        let sb_bit = 1UL << (kd & 63)
        if (seen_words[sw] & sb_bit) != 0UL {
          continue
        }
        seen_words[sw] = seen_words[sw] | sb_bit
        let mut r_lo = csr.offsets[kd]
        let mut r_hi = csr.offsets[kd + 1]
        if r_lo < s0 {
          r_lo = s0
        }
        if r_hi > e0 {
          r_hi = e0
        }
        if r_lo >= r_hi {
          continue
        }
        let run_len = @verified.csr_run_slice_len(r_lo, r_hi, ct.nrows)
        stats.rows_scanned += 1
        stats.logical_rows_scanned += run_len
        if fast_preds.is_empty() {
          for r_idx in r_lo..<r_hi {
            sel_buf[sel_cnt] = r_idx
            sel_cnt += 1
          }
        } else {
          for r_idx in r_lo..<r_hi {
            if eval_fast_preds_row(
                fast_preds, proj_cols, tbl, col_indices, ncols, catalog, stats, r_idx,
              ) {
              sel_buf[sel_cnt] = r_idx
              sel_cnt += 1
            }
          }
        }
      }
      return finalize_scan_batch(
        { len: sel_cnt, sel: Some(sel_buf), cols: proj_cols, },
        cfg.late_mat,
        stats,
      )
    }
    _ => ()
  }

  match (scan_range, ct.cols[base_key_col]) {
    (Some(sr), IntCol(data=kdata, ..)) if sr.base_col == base_key_col &&
      ct.sorted_asc[base_key_col] => {
      let start_idx = lower_bound_int_col(kdata, s0, e0, min_k, true)
      let end_idx = upper_bound_int_col(kdata, start_idx, e0, max_k, true)
      if start_idx >= end_idx {
        return { len: 0, sel: Some([]), cols: proj_cols, }
      }
      if valid_bkeys.length() * 3 < end_idx - start_idx {
        valid_bkeys.sort()
        let sel_buf = FixedArray::make(end_idx - start_idx, 0)
        let mut sel_cnt = 0
        let mut cur_lo = start_idx
        let mut prev_ok = false
        let mut prev_k = 0
        for bk in valid_bkeys {
          if prev_ok && bk == prev_k {
            continue
          }
          prev_ok = true
          prev_k = bk
          if cur_lo >= end_idx {
            break
          }
          let m_lo = gallop_lower_bound_int(kdata, cur_lo, end_idx, bk)
          let mut r_idx = m_lo
          if r_idx < end_idx && kdata[r_idx] == bk {
            stats.rows_scanned += 1
          }
          while r_idx < end_idx && kdata[r_idx] == bk {
            if eval_fast_preds_row(
                fast_preds, proj_cols, tbl, col_indices, ncols, catalog, stats, r_idx,
              ) {
              sel_buf[sel_cnt] = r_idx
              sel_cnt += 1
            }
            r_idx += 1
          }
          stats.logical_rows_scanned += r_idx - m_lo + 1
          cur_lo = r_idx
        }
        return finalize_scan_batch(
          { len: sel_cnt, sel: Some(sel_buf), cols: proj_cols, },
          cfg.late_mat,
          stats,
        )
      }
      return exec_latemat_bloom_range(
        cfg, tbl, ct, col_indices, proj_cols, proj_syns, fast_preds, key_slot, start_idx,
        end_idx, min_k, max_k, bloom, catalog, stats,
      )
    }
    (_, IntCol(..)) =>
      return exec_latemat_bloom_range(
        cfg, tbl, ct, col_indices, proj_cols, proj_syns, fast_preds, key_slot, s0,
        e0, min_k, max_k, bloom, catalog, stats,
      )
    _ => ()
  }
  exec_latemat_scan_range(
    cfg, tbl, ct, col_indices, pushed_preds, s0, e0, catalog, stats,
  )
}

///|
fn exec_latemat_bloom_range(
  cfg : LatematCfg,
  tbl : @types.Table,
  ct : @types.ColTable,
  col_indices : Array[Int32],
  proj_cols : Array[@types.ColVec],
  proj_syns : Array[@types.ColSynopsis],
  fast_preds : Array[FastColPred],
  key_slot : Int32,
  start_idx : Int32,
  end_idx : Int32,
  min_k : Int32,
  max_k : Int32,
  bloom : UInt64,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> SelBatch raise @types.SqlOptError {
  let _ = ct
  let ncols = col_indices.length()
  let (kdata, kvalid, knulls) = match proj_cols[key_slot] {
    IntCol(data~, valid~, has_nulls~) => (data, valid, has_nulls)
    _ => return { len: 0, sel: Some([]), cols: proj_cols, }
  }
  let sel_buf = FixedArray::make(end_idx - start_idx, 0)
  let mut sel_cnt = 0
  let mut base = start_idx >> 6 << 6
  while base < end_idx {
    let w = base >> 6
    let mut rejected = if !cfg.zonemap_csr {
      false
    } else {
      match proj_syns[key_slot] {
        IntZoneMap(min_w~, max_w~, non_empty_w~) =>
          !non_empty_w[w] || max_w[w] < min_k || min_w[w] > max_k
        _ => false
      }
    }
    if !rejected {
      for fp in fast_preds {
        if check_fast_pred_synopsis(
            fp,
            proj_cols,
            proj_syns,
            w,
            cfg.zonemap_csr,
          ) <
          0 {
          rejected = true
          break
        }
      }
    }
    if rejected {
      base += 64
      continue
    }

    stats.rows_scanned += 1
    let lo_bit = if start_idx > base { start_idx - base } else { 0 }
    let hi_bit = @verified.swar_word_bit_range(base, start_idx, end_idx)
    stats.logical_rows_scanned += hi_bit - lo_bit
    let mut mask : UInt64 = if lo_bit == 0 && hi_bit == 64 {
      0xffffffffffffffffUL
    } else {
      let hi_m = if hi_bit >= 64 {
        0xffffffffffffffffUL
      } else {
        (1UL << hi_bit) - 1UL
      }
      hi_m ^ ((1UL << lo_bit) - 1UL)
    }
    if knulls {
      mask = mask & kvalid[w]
    }
    let mut rem = mask
    let mut bm = 0UL
    while rem != 0UL {
      let b = rem.ctz()
      let kv = kdata[base + b]
      if kv >= min_k && kv <= max_k && (bloom & int_bloom_bit(kv)) != 0UL {
        bm = bm | (1UL << b)
      }
      rem = rem & (rem - 1UL)
    }
    mask = bm
    for fp in fast_preds {
      if mask == 0UL {
        break
      }
      let zstat = check_fast_pred_synopsis(
        fp,
        proj_cols,
        proj_syns,
        w,
        cfg.zonemap_csr,
      )
      if zstat < 0 {
        mask = 0UL
        break
      } else if zstat > 0 {
        match fp {
          IntCmpConst(slot~, ..)
          | FloatCmpConst(slot~, ..)
          | StrEqDict(slot~, ..)
          | StrNeDict(slot~, ..) =>
            match proj_cols[slot] {
              IntCol(valid~, has_nulls~, ..)
              | FloatCol(valid~, has_nulls~, ..)
              | BoolCol(valid~, has_nulls~, ..)
              | StrCol(valid~, has_nulls~, ..) =>
                if has_nulls {
                  mask = mask & valid[w]
                }
            }
          _ => ()
        }
        continue
      }
      match fp {
        AlwaysFalse => mask = 0UL
        IntCmpConst(slot~, op~, rhs~) =>
          match proj_cols[slot] {
            IntCol(data~, valid~, has_nulls~) => {
              if has_nulls {
                mask = mask & valid[w]
              }
              let mut r2 = mask
              let mut nm = 0UL
              while r2 != 0UL {
                let b = r2.ctz()
                if eval_int_cmp(op, data[base + b], rhs) {
                  nm = nm | (1UL << b)
                }
                r2 = r2 & (r2 - 1UL)
              }
              mask = nm
            }
            _ => ()
          }
        FloatCmpConst(slot~, op~, rhs~) =>
          match proj_cols[slot] {
            FloatCol(data~, valid~, has_nulls~) => {
              if has_nulls {
                mask = mask & valid[w]
              }
              let mut r2 = mask
              let mut nm = 0UL
              while r2 != 0UL {
                let b = r2.ctz()
                if eval_float_cmp(op, data[base + b], rhs) {
                  nm = nm | (1UL << b)
                }
                r2 = r2 & (r2 - 1UL)
              }
              mask = nm
            }
            _ => ()
          }
        StrEqDict(slot~, dict_id~) =>
          match proj_cols[slot] {
            StrCol(dict_ids~, valid~, has_nulls~, ..) => {
              if has_nulls {
                mask = mask & valid[w]
              }
              let mut r2 = mask
              let mut nm = 0UL
              while r2 != 0UL {
                let b = r2.ctz()
                if dict_ids[base + b] == dict_id {
                  nm = nm | (1UL << b)
                }
                r2 = r2 & (r2 - 1UL)
              }
              mask = nm
            }
            _ => ()
          }
        StrNeDict(slot~, dict_id~) =>
          match proj_cols[slot] {
            StrCol(dict_ids~, valid~, has_nulls~, ..) => {
              if has_nulls {
                mask = mask & valid[w]
              }
              let mut r2 = mask
              let mut nm = 0UL
              while r2 != 0UL {
                let b = r2.ctz()
                if dict_ids[base + b] != dict_id {
                  nm = nm | (1UL << b)
                }
                r2 = r2 & (r2 - 1UL)
              }
              mask = nm
            }
            _ => ()
          }
        IntCmpCol(lslot~, op~, rslot~) =>
          match (proj_cols[lslot], proj_cols[rslot]) {
            (
              IntCol(data=dl, valid=vl, has_nulls=nl),
              IntCol(data=dr, valid=vr, has_nulls=nr),
            ) => {
              if nl {
                mask = mask & vl[w]
              }
              if nr {
                mask = mask & vr[w]
              }
              let mut r2 = mask
              let mut nm = 0UL
              while r2 != 0UL {
                let b = r2.ctz()
                if eval_int_cmp(op, dl[base + b], dr[base + b]) {
                  nm = nm | (1UL << b)
                }
                r2 = r2 & (r2 - 1UL)
              }
              mask = nm
            }
            _ => ()
          }
        ColIsNull(slot~) =>
          match proj_cols[slot] {
            IntCol(valid~, has_nulls~, ..)
            | FloatCol(valid~, has_nulls~, ..)
            | BoolCol(valid~, has_nulls~, ..)
            | StrCol(valid~, has_nulls~, ..) =>
              mask = mask & null_word_bits(valid, has_nulls, w, true)
          }
        ColIsNotNull(slot~) =>
          match proj_cols[slot] {
            IntCol(valid~, has_nulls~, ..)
            | FloatCol(valid~, has_nulls~, ..)
            | BoolCol(valid~, has_nulls~, ..)
            | StrCol(valid~, has_nulls~, ..) =>
              mask = mask & null_word_bits(valid, has_nulls, w, false)
          }
        InSet(slot~, set~, has_unknown~, negated~) =>
          mask = in_set_word_mask(
            set,
            has_unknown,
            negated,
            proj_cols[slot],
            base,
            mask,
          )
        Fallback(pe) => {
          let empty_env : Map[@plan.ColId, @types.Value] = Map([])
          let mut r2 = mask
          let mut nm = 0UL
          while r2 != 0UL {
            let b = r2.ctz()
            let r_idx = base + b
            let src_r = tbl.rows[r_idx]
            let prow = Array::make(ncols, @types.Value::Null)
            for k in 0..<ncols {
              prow[k] = src_r[col_indices[k]]
            }
            if eval_predicate(pe, prow, empty_env, catalog, stats) {
              nm = nm | (1UL << b)
            }
            r2 = r2 & (r2 - 1UL)
          }
          mask = nm
        }
      }
    }
    if mask != 0UL {
      let mut r3 = mask
      while r3 != 0UL {
        let b = r3.ctz()
        sel_buf[sel_cnt] = base + b
        sel_cnt += 1
        r3 = r3 & (r3 - 1UL)
      }
    }
    base += 64
  }
  finalize_scan_batch(
    { len: sel_cnt, sel: Some(sel_buf), cols: proj_cols, },
    cfg.late_mat,
    stats,
  )
}

///|
fn append_match_pair(
  ml_ref : FixedArray[Int32],
  mr_ref : FixedArray[Int32],
  cnt : Int32,
  li : Int32,
  ri : Int32,
) -> (FixedArray[Int32], FixedArray[Int32], Int32) {
  let mut ml = ml_ref
  let mut mr = mr_ref
  if cnt >= ml.length() {
    let ncap = if ml.length() < 32 { 64 } else { ml.length() * 2 }
    let nml = FixedArray::make(ncap, 0)
    let nmr = FixedArray::make(ncap, 0)
    for k in 0..<cnt {
      nml[k] = ml[k]
      nmr[k] = mr[k]
    }
    ml = nml
    mr = nmr
  }
  ml[cnt] = li
  mr[cnt] = ri
  (ml, mr, cnt + 1)
}

///|
fn eval_fast_preds_row(
  fast_preds : Array[FastColPred],
  proj_cols : Array[@types.ColVec],
  tbl : @types.Table,
  col_indices : Array[Int32],
  ncols : Int32,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
  r_idx : Int32,
) -> Bool raise @types.SqlOptError {
  for fp in fast_preds {
    match fp {
      AlwaysFalse => return false
      IntCmpConst(slot~, op~, rhs~) =>
        match proj_cols[slot] {
          IntCol(data~, valid~, has_nulls~) =>
            if (has_nulls && !@types.bitmap_is_valid(valid, r_idx)) ||
              !eval_int_cmp(op, data[r_idx], rhs) {
              return false
            }
          _ => ()
        }
      FloatCmpConst(slot~, op~, rhs~) =>
        match proj_cols[slot] {
          FloatCol(data~, valid~, has_nulls~) =>
            if (has_nulls && !@types.bitmap_is_valid(valid, r_idx)) ||
              !eval_float_cmp(op, data[r_idx], rhs) {
              return false
            }
          _ => ()
        }
      StrEqDict(slot~, dict_id~) =>
        match proj_cols[slot] {
          StrCol(dict_ids~, valid~, has_nulls~, ..) =>
            if (has_nulls && !@types.bitmap_is_valid(valid, r_idx)) ||
              dict_ids[r_idx] != dict_id {
              return false
            }
          _ => ()
        }
      StrNeDict(slot~, dict_id~) =>
        match proj_cols[slot] {
          StrCol(dict_ids~, valid~, has_nulls~, ..) =>
            if (has_nulls && !@types.bitmap_is_valid(valid, r_idx)) ||
              dict_ids[r_idx] == dict_id {
              return false
            }
          _ => ()
        }
      IntCmpCol(lslot~, op~, rslot~) =>
        match (proj_cols[lslot], proj_cols[rslot]) {
          (
            IntCol(data=dl, valid=vl, has_nulls=nl),
            IntCol(data=dr, valid=vr, has_nulls=nr),
          ) =>
            if (nl && !@types.bitmap_is_valid(vl, r_idx)) ||
              (nr && !@types.bitmap_is_valid(vr, r_idx)) ||
              !eval_int_cmp(op, dl[r_idx], dr[r_idx]) {
              return false
            }
          _ => ()
        }
      ColIsNull(slot~) =>
        if !null_probe_truth(!proj_cols[slot].is_valid(r_idx), true) {
          return false
        }
      ColIsNotNull(slot~) =>
        if !null_probe_truth(!proj_cols[slot].is_valid(r_idx), false) {
          return false
        }
      InSet(slot~, set~, has_unknown~, negated~) =>
        if !in_set_pass_row(set, has_unknown, negated, proj_cols[slot], r_idx) {
          return false
        }
      Fallback(pe) => {
        let empty_env : Map[@plan.ColId, @types.Value] = Map([])
        let src_r = tbl.rows[r_idx]
        let prow = Array::make(ncols, @types.Value::Null)
        for k in 0..<ncols {
          prow[k] = src_r[col_indices[k]]
        }
        if !eval_predicate(pe, prow, empty_env, catalog, stats) {
          return false
        }
      }
    }
  }
  true
}

///|
fn exec_col_plan_empty_schema(
  plan : @plan.PhysicalPlan,
  catalog : @types.Catalog,
) -> Array[@types.ColVec] {
  match plan {
    PSeqScan(table_name~, col_indices~, ..) =>
      match catalog.get_table(table_name) {
        Some(tbl) => {
          let ct = tbl.ensure_col_store()
          let out : Array[@types.ColVec] = []
          for ci in col_indices {
            out.push(
              match ct.cols[ci] {
                IntCol(..) => IntCol(data=[], valid=[], has_nulls=false)
                FloatCol(..) => FloatCol(data=[], valid=[], has_nulls=false)
                BoolCol(..) => BoolCol(data=[], valid=[], has_nulls=false)
                StrCol(..) =>
                  StrCol(
                    data=[],
                    dict_ids=[],
                    dict_vals=[],
                    dict_lookup=Map([]),
                    valid=[],
                    has_nulls=false,
                  )
              },
            )
          }
          out
        }
        None => []
      }
    _ => {
      let n = physical_arity(plan)
      let out : Array[@types.ColVec] = []
      for _ in 0..<n {
        out.push(dead_col_vec())
      }
      out
    }
  }
}

///|
fn project_sel_batch(
  sb : SelBatch,
  exprs : Array[@plan.PExpr],
  needed : FixedArray[Bool]?,
  cfg : LatematCfg,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> SelBatch raise @types.SqlOptError {
  if sb.len == 0 {
    return { len: 0, sel: None, cols: [], }
  }
  let mut all_slots = true
  for pe in exprs {
    if !(pe is PSlot(_)) {
      all_slots = false
      break
    }
  }
  if all_slots {
    let out_cols : Array[@types.ColVec] = []
    for pe in exprs {
      match pe {
        PSlot(s) => out_cols.push(sb.cols[s])
        _ => ()
      }
    }
    if !cfg.late_mat {
      stats.tuples_evaluated += @types.valid_word_count(sb.len)
    }
    return finalize_scan_batch(
      { len: sb.len, sel: sb.sel, cols: out_cols, },
      cfg.late_mat,
      stats,
    )
  }
  let mat = materialize_sel_batch(sb)
  if !cfg.late_mat {
    stats.tuples_evaluated += @types.valid_word_count(mat.len)
  }
  let out_cols : Array[@types.ColVec] = []
  for j in 0..<exprs.length() {
    if !slot_is_live(needed, j) {
      out_cols.push(dead_col_vec())
      continue
    }
    let pe = exprs[j]
    match pe {
      PSlot(s) => out_cols.push(mat.cols[s])
      _ =>
        match compile_fused_num_expr(pe, mat.cols) {
          Some(fe) => {
            let nwords = @types.valid_word_count(mat.len)
            if fe.is_int_type() {
              let idata = FixedArray::make(mat.len, 0)
              if !fe.can_be_null() {
                for i in 0..<mat.len {
                  idata[i] = eval_fused_nonnull(fe, i).to_int()
                }
                out_cols.push(
                  IntCol(
                    data=idata,
                    valid=FixedArray::make(nwords, 0xffffffffffffffffUL),
                    has_nulls=false,
                  ),
                )
              } else {
                let v = FixedArray::make(nwords, 0UL)
                let mut hn = false
                for i in 0..<mat.len {
                  let (fv, ok) = eval_fused_checked(fe, i)
                  if ok {
                    idata[i] = fv.to_int()
                    set_valid_bit(v, i)
                  } else {
                    hn = true
                  }
                }
                out_cols.push(IntCol(data=idata, valid=v, has_nulls=hn))
              }
            } else {
              let fdata = FixedArray::make(mat.len, 0.0)
              if !fe.can_be_null() {
                for i in 0..<mat.len {
                  fdata[i] = eval_fused_nonnull(fe, i)
                }
                out_cols.push(
                  FloatCol(
                    data=fdata,
                    valid=FixedArray::make(nwords, 0xffffffffffffffffUL),
                    has_nulls=false,
                  ),
                )
              } else {
                let v = FixedArray::make(nwords, 0UL)
                let mut hn = false
                for i in 0..<mat.len {
                  let (fv, ok) = eval_fused_checked(fe, i)
                  if ok {
                    fdata[i] = fv
                    set_valid_bit(v, i)
                  } else {
                    hn = true
                  }
                }
                out_cols.push(FloatCol(data=fdata, valid=v, has_nulls=hn))
              }
            }
          }
          None => {
            let rows = batch_to_rows(mat)
            let empty_env : Map[@plan.ColId, @types.Value] = Map([])
            let m = exprs.length()
            let prows : Array[Array[@types.Value]] = Array::make(mat.len, [])
            for r in 0..<mat.len {
              let pr = Array::make(m, @types.Value::Null)
              for jj in 0..<m {
                if slot_is_live(needed, jj) {
                  pr[jj] = eval_pexpr(
                    exprs[jj],
                    rows[r],
                    empty_env,
                    catalog,
                    stats,
                  )
                }
              }
              prows[r] = pr
            }
            let fb = rows_to_batch(prows)
            return { len: fb.len, sel: None, cols: fb.cols, }
          }
        }
    }
  }
  { len: mat.len, sel: None, cols: out_cols, }
}

///|
fn exec_latemat_plan(
  cfg : LatematCfg,
  plan : @plan.PhysicalPlan,
  needed : FixedArray[Bool]?,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> SelBatch raise @types.SqlOptError {
  let needed : FixedArray[Bool]? = if cfg.late_mat { needed } else { None }
  match plan {
    PVectorTier(input~, ..) =>
      exec_latemat_plan(cfg, input, needed, catalog, stats)
    PSeqScan(table_name~, col_indices~, pushed_preds~, scan_range~, ..) => {
      let tbl = match catalog.get_table(table_name) {
        Some(t) => t
        None => raise @types.ExecError("Table not found: " + table_name)
      }
      let ct = tbl.ensure_col_store()
      let (s_idx, e_idx) = compute_csr_scan_bounds(
        tbl,
        ct,
        scan_range,
        cfg.zonemap_csr,
      )
      exec_latemat_scan_range(
        cfg, tbl, ct, col_indices, pushed_preds, s_idx, e_idx, catalog, stats,
      )
    }
    PHashJoin(
      left~,
      right~,
      kind~,
      build_left~,
      runtime_filter~,
      left_keys=[PSlot(lk_slot)],
      right_keys=[PSlot(rk_slot)],
      left_arity~,
      right_arity~,
      residual=None,
      ..
    ) if kind != Cross && kind != Right && kind != Full => {
      let l_needed = FixedArray::make(left_arity, false)
      if lk_slot >= 0 && lk_slot < left_arity {
        l_needed[lk_slot] = true
      }
      for s in 0..<left_arity {
        if slot_is_live(needed, s) {
          l_needed[s] = true
        }
      }
      let r_needed = FixedArray::make(right_arity, false)
      if rk_slot >= 0 && rk_slot < right_arity {
        r_needed[rk_slot] = true
      }
      if kind != Semi && kind != Anti {
        for s in 0..<right_arity {
          if slot_is_live(needed, left_arity + s) {
            r_needed[s] = true
          }
        }
      }
      let actual_build_left = if kind == Inner || kind == Semi {
        build_left
      } else {
        false
      }
      if actual_build_left {
        let lb = exec_latemat_plan(cfg, left, Some(l_needed), catalog, stats)
        if lb.len == 0 {
          return { len: 0, sel: None, cols: [], }
        }
        if lb.cols.length() > lk_slot {
          match lb.cols[lk_slot] {
            IntCol(data=ldata, valid=lvalid, has_nulls=lnulls) => {
              // Precompute build-side key bounds once for CSR / Fused Perfect-Hash Scan-Probe!
              let mut min_bk = 0x7fffffff
              let mut max_bk = -0x7fffffff - 1
              let mut valid_cnt = 0
              for i in 0..<lb.len {
                let li = phys_idx(lb.sel, i)
                if !lnulls || @types.bitmap_is_valid(lvalid, li) {
                  let kv = ldata[li]
                  if kv < min_bk {
                    min_bk = kv
                  }
                  if kv > max_bk {
                    max_bk = kv
                  }
                  valid_cnt += 1
                }
              }
              if valid_cnt == 0 {
                return { len: 0, sel: None, cols: [], }
              }
              let span64 = max_bk.to_int64() - min_bk.to_int64()
              let mut tried_dir_map = false

              // Fast Fused Path when `right` is a base `PSeqScan` (`Inner` or `Semi`)!
              match (kind, right) {
                (
                  Inner
                  | Semi,
                  PSeqScan(
                    table_name~,
                    col_indices~,
                    pushed_preds~,
                    scan_range~,
                    ..
                  ),
                ) =>
                  match catalog.get_table(table_name) {
                    Some(rtbl) => {
                      let rct = rtbl.ensure_col_store()
                      let base_rk = col_indices[rk_slot]
                      let (s0, e0) = compute_csr_scan_bounds(
                        rtbl,
                        rct,
                        scan_range,
                        cfg.zonemap_csr,
                      )
                      let r_proj_cols : Array[@types.ColVec] = []
                      let r_proj_syns : Array[@types.ColSynopsis] = []
                      let r_col_types : Array[@types.DataType] = Array(
                        capacity=col_indices.length(),
                      )
                      for ci in col_indices {
                        r_proj_cols.push(rct.cols[ci])
                        r_proj_syns.push(rct.synopses[ci])
                        r_col_types.push(rtbl.columns[ci].col_type)
                      }
                      if s0 >= e0 {
                        return { len: 0, sel: None, cols: [], }
                      }
                      let r_fast_preds : Array[FastColPred] = []
                      let mut r_always_false = false
                      for p in pushed_preds {
                        let fp = compile_fast_col_pred(
                          p,
                          r_proj_cols,
                          col_types=Some(r_col_types),
                        )
                        if fp is AlwaysFalse {
                          r_always_false = true
                          break
                        }
                        r_fast_preds.push(fp)
                      }
                      if r_always_false {
                        return { len: 0, sel: None, cols: [], }
                      }
                      let rncols = col_indices.length()
                      let single_int_cmp : (
                        FixedArray[Int32],
                        Bool,
                        @sql.BinOp,
                        Int32,
                      )? = if r_fast_preds.length() == 1 {
                        match r_fast_preds[0] {
                          IntCmpConst(slot=ps, op=pop, rhs=prhs) =>
                            match r_proj_cols[ps] {
                              IntCol(data=pda, has_nulls=pn, ..) =>
                                Some((pda, pn, pop, prhs))
                              _ => None
                            }
                          _ => None
                        }
                      } else {
                        None
                      }

                      // Subcase A: Direct $O(1)$ CSR Index Join (`orders ⋈ lineitem`, `lineitem ⋈ part`, etc.)!
                      let mut lb_strictly_asc = true
                      let mut prev_lk_ok = false
                      let mut prev_lk_v = 0
                      for i in 0..<lb.len {
                        let li = phys_idx(lb.sel, i)
                        if lnulls && !@types.bitmap_is_valid(lvalid, li) {
                          continue
                        }
                        let v = ldata[li]
                        if prev_lk_ok && v <= prev_lk_v {
                          lb_strictly_asc = false
                          break
                        }
                        prev_lk_ok = true
                        prev_lk_v = v
                      }
                      match (if cfg.zonemap_csr { rct.csr } else { None }) {
                        Some(csr) if kind == Inner &&
                          csr.col_idx == base_rk &&
                          lb_strictly_asc &&
                          lb.len <= (e0 - s0) * 4 => {
                          let init_cap = if lb.len < 32 {
                            32
                          } else {
                            lb.len * 2
                          }
                          let mut ml = FixedArray::make(init_cap, 0)
                          let mut mr = FixedArray::make(init_cap, 0)
                          let mut mcnt = 0
                          let mut touched_keys = 0
                          for i in 0..<lb.len {
                            let li = phys_idx(lb.sel, i)
                            if lnulls && !@types.bitmap_is_valid(lvalid, li) {
                              continue
                            }
                            let lkv = ldata[li]
                            if lkv < csr.min_key || lkv > csr.max_key {
                              continue
                            }
                            let kd = lkv - csr.min_key
                            let mut r_lo = csr.offsets[kd]
                            let mut r_hi = csr.offsets[kd + 1]
                            if r_lo < s0 {
                              r_lo = s0
                            }
                            if r_hi > e0 {
                              r_hi = e0
                            }
                            if r_lo >= r_hi {
                              continue
                            }
                            touched_keys += 1
                            if r_fast_preds.is_empty() {
                              for r_idx in r_lo..<r_hi {
                                let res = append_match_pair(
                                  ml, mr, mcnt, li, r_idx,
                                )
                                ml = res.0
                                mr = res.1
                                mcnt = res.2
                              }
                            } else {
                              match single_int_cmp {
                                Some((pda, pn, pop, prhs)) if !pn =>
                                  for r_idx in r_lo..<r_hi {
                                    if eval_int_cmp(pop, pda[r_idx], prhs) {
                                      let res = append_match_pair(
                                        ml, mr, mcnt, li, r_idx,
                                      )
                                      ml = res.0
                                      mr = res.1
                                      mcnt = res.2
                                    }
                                  }
                                _ =>
                                  for r_idx in r_lo..<r_hi {
                                    if eval_fast_preds_row(
                                        r_fast_preds, r_proj_cols, rtbl, col_indices,
                                        rncols, catalog, stats, r_idx,
                                      ) {
                                      let res = append_match_pair(
                                        ml, mr, mcnt, li, r_idx,
                                      )
                                      ml = res.0
                                      mr = res.1
                                      mcnt = res.2
                                    }
                                  }
                              }
                            }
                          }
                          stats.rows_scanned += @types.valid_word_count(
                            touched_keys,
                          )
                          stats.logical_rows_scanned += touched_keys
                          stats.hash_probes += @types.valid_word_count(lb.len)
                          stats.logical_hash_probes += lb.len
                          if r_proj_cols.is_empty() {
                            return { len: mcnt, sel: Some(ml), cols: lb.cols, }
                          }
                          let out_cols = gather_join_out_cols(
                            lb.cols,
                            r_proj_cols,
                            ml,
                            mr,
                            mcnt,
                            true,
                            needed,
                          )
                          return { len: mcnt, sel: None, cols: out_cols, }
                        }
                        _ => ()
                      }

                      // Subcase B: Fused `dir_map` Perfect-Hash Scan-Probe (single pass over `right`)!
                      match r_proj_cols[rk_slot] {
                        IntCol(data=rdata, valid=rvalid, has_nulls=rnulls) if cfg.zonemap_csr &&
                          span64 >= 0L &&
                          span64 <= 4096L => {
                          tried_dir_map = true
                          let span = span64.to_int()
                          let dir_map = FixedArray::make(span + 1, -1)
                          let mut unique_ok = true
                          for i in 0..<lb.len {
                            let li = phys_idx(lb.sel, i)
                            if !lnulls || @types.bitmap_is_valid(lvalid, li) {
                              let d = ldata[li] - min_bk
                              if dir_map[d] >= 0 {
                                unique_ok = false
                                break
                              }
                              dir_map[d] = if kind == Semi { i } else { li }
                            }
                          }
                          if unique_ok {
                            stats.hash_builds += 1
                            stats.logical_hash_builds += lb.len
                            if kind == Semi {
                              let matched = FixedArray::make(lb.len, false)
                              let mut rem_unmatched = valid_cnt
                              let mut scanned_blocks = 0
                              let mut scanned_rows = 0
                              let mut probed_rows = 0
                              let mut base = s0 >> 6 << 6
                              while base < e0 && rem_unmatched > 0 {
                                let w = base >> 6
                                let mut rejected = match r_proj_syns[rk_slot] {
                                  IntZoneMap(min_w~, max_w~, non_empty_w~) =>
                                    !non_empty_w[w] ||
                                    max_w[w] < min_bk ||
                                    min_w[w] > max_bk
                                  _ => false
                                }
                                if !rejected {
                                  for fp in r_fast_preds {
                                    if check_word_synopsis(
                                        fp,
                                        r_proj_syns,
                                        w,
                                        cfg.zonemap_csr,
                                      ) <
                                      0 {
                                      rejected = true
                                      break
                                    }
                                  }
                                }
                                if rejected {
                                  base += 64
                                  continue
                                }
                                scanned_blocks += 1
                                let _ = scanned_rows
                                scanned_rows += (if e0 < base + 64 {
                                    e0
                                  } else {
                                    base + 64
                                  }) -
                                  (if s0 > base { s0 } else { base })
                                let b_lo = if s0 > base { s0 } else { base }
                                let b_hi = if e0 < base + 64 {
                                  e0
                                } else {
                                  base + 64
                                }
                                match single_int_cmp {
                                  Some((pda, pn, pop, prhs)) if !rnulls && !pn =>
                                    for r_idx in b_lo..<b_hi {
                                      if eval_int_cmp(pop, pda[r_idx], prhs) {
                                        let rk = rdata[r_idx]
                                        if rk >= min_bk && rk <= max_bk {
                                          probed_rows += 1
                                          let slot_i = dir_map[rk - min_bk]
                                          if slot_i >= 0 && !matched[slot_i] {
                                            matched[slot_i] = true
                                            rem_unmatched -= 1
                                            if rem_unmatched == 0 {
                                              break
                                            }
                                          }
                                        }
                                      }
                                    }
                                  _ =>
                                    for r_idx in b_lo..<b_hi {
                                      if !rnulls ||
                                        @types.bitmap_is_valid(rvalid, r_idx) {
                                        let rk = rdata[r_idx]
                                        if rk >= min_bk && rk <= max_bk {
                                          probed_rows += 1
                                          let slot_i = dir_map[rk - min_bk]
                                          if slot_i >= 0 &&
                                            !matched[slot_i] &&
                                            (
                                              r_fast_preds.is_empty() ||
                                              eval_fast_preds_row(
                                                r_fast_preds, r_proj_cols, rtbl,
                                                col_indices, rncols, catalog, stats,
                                                r_idx,
                                              )
                                            ) {
                                            matched[slot_i] = true
                                            rem_unmatched -= 1
                                            if rem_unmatched == 0 {
                                              break
                                            }
                                          }
                                        }
                                      }
                                    }
                                }
                                base += 64
                              }
                              stats.rows_scanned += scanned_blocks
                              stats.logical_rows_scanned += scanned_rows
                              stats.hash_probes += scanned_blocks
                              stats.logical_hash_probes += probed_rows
                              let out_sel = FixedArray::make(lb.len, 0)
                              let mut out_cnt = 0
                              for i in 0..<lb.len {
                                if matched[i] {
                                  out_sel[out_cnt] = phys_idx(lb.sel, i)
                                  out_cnt += 1
                                }
                              }
                              return {
                                len: out_cnt,
                                sel: Some(out_sel),
                                cols: lb.cols,
                              }
                            }
                            let init_cap = if lb.len < 32 {
                              32
                            } else {
                              lb.len * 2
                            }
                            let mut ml = FixedArray::make(init_cap, 0)
                            let mut mr = FixedArray::make(init_cap, 0)
                            let mut mcnt = 0
                            let mut scanned_blocks = 0
                            let mut scanned_rows = 0
                            let mut probed_rows = 0
                            let mut base = s0 >> 6 << 6
                            let single_str_eq : (FixedArray[Int32], Bool, Int32)? = if r_fast_preds.length() ==
                              1 {
                              match r_fast_preds[0] {
                                StrEqDict(slot=ps, dict_id=pdid) =>
                                  match r_proj_cols[ps] {
                                    StrCol(dict_ids=pdi, has_nulls=pn, ..) =>
                                      Some((pdi, pn, pdid))
                                    _ => None
                                  }
                                _ => None
                              }
                            } else {
                              None
                            }
                            while base < e0 {
                              let w = base >> 6
                              let mut rejected = match r_proj_syns[rk_slot] {
                                IntZoneMap(min_w~, max_w~, non_empty_w~) =>
                                  !non_empty_w[w] ||
                                  max_w[w] < min_bk ||
                                  min_w[w] > max_bk
                                _ => false
                              }
                              if !rejected {
                                for fp in r_fast_preds {
                                  if check_word_synopsis(
                                      fp,
                                      r_proj_syns,
                                      w,
                                      cfg.zonemap_csr,
                                    ) <
                                    0 {
                                    rejected = true
                                    break
                                  }
                                }
                              }
                              if rejected {
                                base += 64
                                continue
                              }
                              scanned_blocks += 1
                              scanned_rows += (if e0 < base + 64 {
                                  e0
                                } else {
                                  base + 64
                                }) -
                                (if s0 > base { s0 } else { base })
                              let b_lo = if s0 > base { s0 } else { base }
                              let b_hi = if e0 < base + 64 {
                                e0
                              } else {
                                base + 64
                              }
                              if r_fast_preds.is_empty() && !rnulls {
                                for r_idx in b_lo..<b_hi {
                                  let rk = rdata[r_idx]
                                  if rk >= min_bk && rk <= max_bk {
                                    probed_rows += 1
                                    let hit = dir_map[rk - min_bk]
                                    if hit >= 0 {
                                      let res = append_match_pair(
                                        ml, mr, mcnt, hit, r_idx,
                                      )
                                      ml = res.0
                                      mr = res.1
                                      mcnt = res.2
                                    }
                                  }
                                }
                              } else {
                                match (single_str_eq, single_int_cmp) {
                                  (Some((pdi, pn, pdid)), _) if !rnulls && !pn =>
                                    for r_idx in b_lo..<b_hi {
                                      if pdi[r_idx] == pdid {
                                        let rk = rdata[r_idx]
                                        if rk >= min_bk && rk <= max_bk {
                                          probed_rows += 1
                                          let hit = dir_map[rk - min_bk]
                                          if hit >= 0 {
                                            let res = append_match_pair(
                                              ml, mr, mcnt, hit, r_idx,
                                            )
                                            ml = res.0
                                            mr = res.1
                                            mcnt = res.2
                                          }
                                        }
                                      }
                                    }
                                  (_, Some((pda, pn, pop, prhs))) if !rnulls &&
                                    !pn =>
                                    for r_idx in b_lo..<b_hi {
                                      if eval_int_cmp(pop, pda[r_idx], prhs) {
                                        let rk = rdata[r_idx]
                                        if rk >= min_bk && rk <= max_bk {
                                          probed_rows += 1
                                          let hit = dir_map[rk - min_bk]
                                          if hit >= 0 {
                                            let res = append_match_pair(
                                              ml, mr, mcnt, hit, r_idx,
                                            )
                                            ml = res.0
                                            mr = res.1
                                            mcnt = res.2
                                          }
                                        }
                                      }
                                    }
                                  _ =>
                                    for r_idx in b_lo..<b_hi {
                                      if !rnulls ||
                                        @types.bitmap_is_valid(rvalid, r_idx) {
                                        let rk = rdata[r_idx]
                                        if rk >= min_bk && rk <= max_bk {
                                          probed_rows += 1
                                          let hit = dir_map[rk - min_bk]
                                          if hit >= 0 &&
                                            (
                                              r_fast_preds.is_empty() ||
                                              eval_fast_preds_row(
                                                r_fast_preds, r_proj_cols, rtbl,
                                                col_indices, rncols, catalog, stats,
                                                r_idx,
                                              )
                                            ) {
                                            let res = append_match_pair(
                                              ml, mr, mcnt, hit, r_idx,
                                            )
                                            ml = res.0
                                            mr = res.1
                                            mcnt = res.2
                                          }
                                        }
                                      }
                                    }
                                }
                              }
                              base += 64
                            }
                            stats.rows_scanned += scanned_blocks
                            stats.logical_rows_scanned += scanned_rows
                            stats.hash_probes += scanned_blocks
                            stats.logical_hash_probes += probed_rows
                            if r_proj_cols.is_empty() {
                              return {
                                len: mcnt,
                                sel: Some(ml),
                                cols: lb.cols,
                              }
                            }
                            let out_cols = gather_join_out_cols(
                              lb.cols,
                              r_proj_cols,
                              ml,
                              mr,
                              mcnt,
                              true,
                              needed,
                            )
                            return { len: mcnt, sel: None, cols: out_cols, }
                          }
                        }
                        _ => ()
                      }
                    }
                    None => ()
                  }
                _ => ()
              }

              let rb = match (runtime_filter, right) {
                (
                  true,
                  PSeqScan(
                    table_name~,
                    col_indices~,
                    pushed_preds~,
                    scan_range~,
                    ..
                  ),
                ) =>
                  match catalog.get_table(table_name) {
                    Some(rtbl) =>
                      exec_latemat_probe_int(
                        cfg,
                        rtbl,
                        rtbl.ensure_col_store(),
                        col_indices,
                        pushed_preds,
                        scan_range,
                        rk_slot,
                        lb.cols[lk_slot],
                        lb.sel,
                        lb.len,
                        catalog,
                        stats,
                      )
                    None =>
                      exec_latemat_plan(
                        cfg,
                        right,
                        Some(r_needed),
                        catalog,
                        stats,
                      )
                  }
                _ =>
                  exec_latemat_plan(cfg, right, Some(r_needed), catalog, stats)
              }
              if rb.len == 0 {
                return { len: 0, sel: None, cols: [], }
              }
              if rb.cols.length() > rk_slot {
                match rb.cols[rk_slot] {
                  IntCol(data=rdata, valid=rvalid, has_nulls=rnulls) => {
                    if cfg.zonemap_csr &&
                      !tried_dir_map &&
                      kind == Inner &&
                      span64 >= 0L &&
                      span64 <= 4096L {
                      let span = span64.to_int()
                      let dir_map = FixedArray::make(span + 1, -1)
                      let mut unique_ok = true
                      for i in 0..<lb.len {
                        let li = phys_idx(lb.sel, i)
                        if !lnulls || @types.bitmap_is_valid(lvalid, li) {
                          let d = ldata[li] - min_bk
                          if dir_map[d] >= 0 {
                            unique_ok = false
                            break
                          }
                          dir_map[d] = li
                        }
                      }
                      if unique_ok {
                        stats.hash_builds += 1
                        stats.logical_hash_builds += lb.len
                        stats.hash_probes += @types.valid_word_count(rb.len)
                        stats.logical_hash_probes += rb.len
                        let init_cap = if rb.len < 32 { 32 } else { rb.len }
                        let mut ml = FixedArray::make(init_cap, 0)
                        let mut mr = FixedArray::make(init_cap, 0)
                        let mut mcnt = 0
                        if !rnulls {
                          for j in 0..<rb.len {
                            let rj = phys_idx(rb.sel, j)
                            let rk = rdata[rj]
                            if rk >= min_bk && rk <= max_bk {
                              let hit = dir_map[rk - min_bk]
                              if hit >= 0 {
                                let res = append_match_pair(
                                  ml, mr, mcnt, hit, rj,
                                )
                                ml = res.0
                                mr = res.1
                                mcnt = res.2
                              }
                            }
                          }
                        } else {
                          for j in 0..<rb.len {
                            let rj = phys_idx(rb.sel, j)
                            if @types.bitmap_is_valid(rvalid, rj) {
                              let rk = rdata[rj]
                              if rk >= min_bk && rk <= max_bk {
                                let hit = dir_map[rk - min_bk]
                                if hit >= 0 {
                                  let res = append_match_pair(
                                    ml, mr, mcnt, hit, rj,
                                  )
                                  ml = res.0
                                  mr = res.1
                                  mcnt = res.2
                                }
                              }
                            }
                          }
                        }
                        if rb.cols.is_empty() {
                          return { len: mcnt, sel: Some(ml), cols: lb.cols, }
                        }
                        let out_cols = gather_join_out_cols(
                          lb.cols,
                          rb.cols,
                          ml,
                          mr,
                          mcnt,
                          true,
                          needed,
                        )
                        return { len: mcnt, sel: None, cols: out_cols, }
                      }
                    }

                    if cfg.zonemap_csr &&
                      kind == Inner &&
                      span64 >= 0L &&
                      span64 <= 4096L {
                      let span = span64.to_int()
                      let dir_heads = FixedArray::make(span + 1, -1)
                      let next_link = FixedArray::make(lb.len, -1)
                      let build_phys = FixedArray::make(lb.len, 0)
                      for i in 0..<lb.len {
                        let li = phys_idx(lb.sel, i)
                        build_phys[i] = li
                        if !lnulls || @types.bitmap_is_valid(lvalid, li) {
                          let d = ldata[li] - min_bk
                          next_link[i] = dir_heads[d]
                          dir_heads[d] = i
                        }
                      }
                      stats.hash_builds += 1
                      stats.logical_hash_builds += lb.len
                      stats.hash_probes += @types.valid_word_count(rb.len)
                      stats.logical_hash_probes += rb.len
                      let init_cap = if rb.len < 32 { 32 } else { rb.len }
                      let mut ml = FixedArray::make(init_cap, 0)
                      let mut mr = FixedArray::make(init_cap, 0)
                      let mut mcnt = 0
                      for j in 0..<rb.len {
                        let rj = phys_idx(rb.sel, j)
                        if !rnulls || @types.bitmap_is_valid(rvalid, rj) {
                          let rk = rdata[rj]
                          if rk >= min_bk && rk <= max_bk {
                            let mut cur = dir_heads[rk - min_bk]
                            while cur >= 0 {
                              let res = append_match_pair(
                                ml,
                                mr,
                                mcnt,
                                build_phys[cur],
                                rj,
                              )
                              ml = res.0
                              mr = res.1
                              mcnt = res.2
                              cur = next_link[cur]
                            }
                          }
                        }
                      }
                      if rb.cols.is_empty() {
                        return { len: mcnt, sel: Some(ml), cols: lb.cols, }
                      }
                      let out_cols = gather_join_out_cols(
                        lb.cols,
                        rb.cols,
                        ml,
                        mr,
                        mcnt,
                        true,
                        needed,
                      )
                      return { len: mcnt, sel: None, cols: out_cols, }
                    }

                    let cap = next_pow2_cap(lb.len)
                    let mask = cap - 1
                    let heads = FixedArray::make(cap, -1)
                    let next_link = FixedArray::make(lb.len, -1)
                    let build_phys = FixedArray::make(lb.len, 0)
                    let build_keys_flat = FixedArray::make(lb.len, 0)
                    for i in 0..<lb.len {
                      let li = phys_idx(lb.sel, i)
                      build_phys[i] = li
                      if !lnulls || @types.bitmap_is_valid(lvalid, li) {
                        let kv = ldata[li]
                        build_keys_flat[i] = kv
                        let h = hash_i32_fast(kv) & mask
                        next_link[i] = heads[h]
                        heads[h] = i
                      }
                    }
                    stats.hash_builds += @types.valid_word_count(lb.len)
                    stats.logical_hash_builds += lb.len
                    stats.hash_probes += @types.valid_word_count(rb.len)
                    stats.logical_hash_probes += rb.len
                    if kind == Semi {
                      let matched = FixedArray::make(lb.len, false)
                      for j in 0..<rb.len {
                        let rj = phys_idx(rb.sel, j)
                        if !rnulls || @types.bitmap_is_valid(rvalid, rj) {
                          let rk = rdata[rj]
                          let mut cur = heads[hash_i32_fast(rk) & mask]
                          while cur >= 0 {
                            if !matched[cur] && build_keys_flat[cur] == rk {
                              matched[cur] = true
                            }
                            cur = next_link[cur]
                          }
                        }
                      }
                      let out_sel = FixedArray::make(lb.len, 0)
                      let mut out_cnt = 0
                      for i in 0..<lb.len {
                        if matched[i] {
                          out_sel[out_cnt] = build_phys[i]
                          out_cnt += 1
                        }
                      }
                      return {
                        len: out_cnt,
                        sel: Some(out_sel),
                        cols: lb.cols,
                      }
                    } else {
                      let init_cap = if rb.len < 32 { 32 } else { rb.len }
                      let mut ml = FixedArray::make(init_cap, 0)
                      let mut mr = FixedArray::make(init_cap, 0)
                      let mut mcnt = 0
                      for j in 0..<rb.len {
                        let rj = phys_idx(rb.sel, j)
                        if !rnulls || @types.bitmap_is_valid(rvalid, rj) {
                          let rk = rdata[rj]
                          let mut cur = heads[hash_i32_fast(rk) & mask]
                          while cur >= 0 {
                            if build_keys_flat[cur] == rk {
                              let res = append_match_pair(
                                ml,
                                mr,
                                mcnt,
                                build_phys[cur],
                                rj,
                              )
                              ml = res.0
                              mr = res.1
                              mcnt = res.2
                            }
                            cur = next_link[cur]
                          }
                        }
                      }
                      stats.join_comparisons += @types.valid_word_count(mcnt)
                      stats.logical_join_cmps += mcnt
                      if rb.cols.is_empty() {
                        return { len: mcnt, sel: Some(ml), cols: lb.cols, }
                      }
                      let out_cols = gather_join_out_cols(
                        lb.cols,
                        rb.cols,
                        ml,
                        mr,
                        mcnt,
                        true,
                        needed,
                      )
                      return { len: mcnt, sel: None, cols: out_cols, }
                    }
                  }
                  _ => ()
                }
              }
            }
            _ => ()
          }
        }
      } else {
        let rb = exec_latemat_plan(cfg, right, Some(r_needed), catalog, stats)
        if rb.len == 0 && (kind == Inner || kind == Semi) {
          return { len: 0, sel: None, cols: [], }
        }
        let r_is_int = if rb.cols.length() > rk_slot {
          rb.cols[rk_slot] is IntCol(..)
        } else {
          false
        }
        if r_is_int || rb.len == 0 {
          let (rdata, rvalid, rnulls) = if rb.len > 0 {
            match rb.cols[rk_slot] {
              IntCol(data~, valid~, has_nulls~) => (data, valid, has_nulls)
              _ => (FixedArray::make(0, 0), FixedArray::make(0, 0UL), false)
            }
          } else {
            (FixedArray::make(0, 0), FixedArray::make(0, 0UL), false)
          }
          let use_rf = runtime_filter &&
            (kind == Inner || kind == Semi) &&
            rb.len > 0
          let lb = match (use_rf, left) {
            (
              true,
              PSeqScan(
                table_name~,
                col_indices~,
                pushed_preds~,
                scan_range~,
                ..
              ),
            ) =>
              match catalog.get_table(table_name) {
                Some(ltbl) =>
                  exec_latemat_probe_int(
                    cfg,
                    ltbl,
                    ltbl.ensure_col_store(),
                    col_indices,
                    pushed_preds,
                    scan_range,
                    lk_slot,
                    rb.cols[rk_slot],
                    rb.sel,
                    rb.len,
                    catalog,
                    stats,
                  )
                None =>
                  exec_latemat_plan(cfg, left, Some(l_needed), catalog, stats)
              }
            _ => exec_latemat_plan(cfg, left, Some(l_needed), catalog, stats)
          }
          if lb.len == 0 {
            return { len: 0, sel: None, cols: [], }
          }
          if lb.cols.length() > lk_slot {
            match lb.cols[lk_slot] {
              IntCol(data=ldata, valid=lvalid, has_nulls=lnulls) => {
                // Fast 64-Bit Bitset Membership for SemiJoin & AntiJoin (`Q04`, `Q05`!)
                if (kind == Semi || kind == Anti) && rb.len > 0 {
                  let mut min_rk = 0x7fffffff
                  let mut max_rk = -0x7fffffff - 1
                  let mut has_any_r = false
                  for j in 0..<rb.len {
                    let rj = phys_idx(rb.sel, j)
                    if !rnulls || @types.bitmap_is_valid(rvalid, rj) {
                      let kv = rdata[rj]
                      if kv < min_rk {
                        min_rk = kv
                      }
                      if kv > max_rk {
                        max_rk = kv
                      }
                      has_any_r = true
                    }
                  }
                  if !has_any_r {
                    if kind == Semi {
                      return { len: 0, sel: None, cols: [], }
                    } else {
                      return lb
                    }
                  }
                  let rspan64 = max_rk.to_int64() - min_rk.to_int64()
                  if cfg.zonemap_csr && rspan64 >= 0L && rspan64 <= 16384L {
                    let rspan = rspan64.to_int()
                    let kbits = FixedArray::make(
                      @types.valid_word_count(rspan + 1),
                      0UL,
                    )
                    for j in 0..<rb.len {
                      let rj = phys_idx(rb.sel, j)
                      if !rnulls || @types.bitmap_is_valid(rvalid, rj) {
                        let d = rdata[rj] - min_rk
                        kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
                      }
                    }
                    stats.hash_builds += 1
                    stats.logical_hash_builds += rb.len
                    stats.hash_probes += @types.valid_word_count(lb.len)
                    stats.logical_hash_probes += lb.len
                    let out_sel = FixedArray::make(lb.len, 0)
                    let mut out_cnt = 0
                    for i in 0..<lb.len {
                      let li = phys_idx(lb.sel, i)
                      let matched = if lnulls &&
                        !@types.bitmap_is_valid(lvalid, li) {
                        false
                      } else {
                        let lk = ldata[li]
                        if lk < min_rk || lk > max_rk {
                          false
                        } else {
                          let d = lk - min_rk
                          ((kbits[d >> 6] >> (d & 63)) & 1UL) != 0UL
                        }
                      }
                      if (kind == Semi && matched) || (kind == Anti && !matched) {
                        out_sel[out_cnt] = li
                        out_cnt += 1
                      }
                    }
                    return { len: out_cnt, sel: Some(out_sel), cols: lb.cols, }
                  }
                }

                // Direct-Array Perfect Hash & Direct-Address Chaining for build-right `Inner` / `Left` Join (`Q05`, `Q06`, `Q07`)!
                if (kind == Inner || kind == Left) && rb.len > 0 {
                  let mut min_rk = 0x7fffffff
                  let mut max_rk = -0x7fffffff - 1
                  let mut has_any_r = false
                  for j in 0..<rb.len {
                    let rj = phys_idx(rb.sel, j)
                    if !rnulls || @types.bitmap_is_valid(rvalid, rj) {
                      let kv = rdata[rj]
                      if kv < min_rk {
                        min_rk = kv
                      }
                      if kv > max_rk {
                        max_rk = kv
                      }
                      has_any_r = true
                    }
                  }
                  if has_any_r {
                    let rspan64 = max_rk.to_int64() - min_rk.to_int64()
                    if cfg.zonemap_csr && rspan64 >= 0L && rspan64 <= 4096L {
                      let rspan = rspan64.to_int()
                      let dir_map = FixedArray::make(rspan + 1, -1)
                      let mut unique_ok = true
                      for j in 0..<rb.len {
                        let rj = phys_idx(rb.sel, j)
                        if !rnulls || @types.bitmap_is_valid(rvalid, rj) {
                          let d = rdata[rj] - min_rk
                          if dir_map[d] >= 0 {
                            unique_ok = false
                            break
                          }
                          dir_map[d] = rj
                        }
                      }
                      let r_cols_src = if rb.cols.is_empty() {
                        exec_col_plan_empty_schema(right, catalog)
                      } else {
                        rb.cols
                      }
                      if unique_ok {
                        stats.hash_builds += 1
                        stats.logical_hash_builds += rb.len
                        stats.hash_probes += @types.valid_word_count(lb.len)
                        stats.logical_hash_probes += lb.len
                        let init_cap = if lb.len < 32 { 32 } else { lb.len }
                        let mut ml = FixedArray::make(init_cap, 0)
                        let mut mr = FixedArray::make(init_cap, 0)
                        let mut mcnt = 0
                        for i in 0..<lb.len {
                          let li = phys_idx(lb.sel, i)
                          let hit = if lnulls &&
                            !@types.bitmap_is_valid(lvalid, li) {
                            -1
                          } else {
                            let lk = ldata[li]
                            if lk >= min_rk && lk <= max_rk {
                              dir_map[lk - min_rk]
                            } else {
                              -1
                            }
                          }
                          if hit >= 0 {
                            let res = append_match_pair(ml, mr, mcnt, li, hit)
                            ml = res.0
                            mr = res.1
                            mcnt = res.2
                          } else if kind == Left {
                            let res = append_match_pair(ml, mr, mcnt, li, -1)
                            ml = res.0
                            mr = res.1
                            mcnt = res.2
                          }
                        }
                        let out_cols = gather_join_out_cols(
                          lb.cols,
                          r_cols_src,
                          ml,
                          mr,
                          mcnt,
                          kind == Inner,
                          needed,
                        )
                        return { len: mcnt, sel: None, cols: out_cols, }
                      } else {
                        let dir_heads = FixedArray::make(rspan + 1, -1)
                        let next_link = FixedArray::make(rb.len, -1)
                        let r_phys = FixedArray::make(rb.len, 0)
                        for j in 0..<rb.len {
                          let rj = phys_idx(rb.sel, j)
                          r_phys[j] = rj
                          if !rnulls || @types.bitmap_is_valid(rvalid, rj) {
                            let d = rdata[rj] - min_rk
                            next_link[j] = dir_heads[d]
                            dir_heads[d] = j
                          }
                        }
                        stats.hash_builds += 1
                        stats.logical_hash_builds += rb.len
                        stats.hash_probes += @types.valid_word_count(lb.len)
                        stats.logical_hash_probes += lb.len
                        let init_cap = if lb.len < 32 { 32 } else { lb.len * 2 }
                        let mut ml = FixedArray::make(init_cap, 0)
                        let mut mr = FixedArray::make(init_cap, 0)
                        let mut mcnt = 0
                        for i in 0..<lb.len {
                          let li = phys_idx(lb.sel, i)
                          let mut matched = false
                          if !lnulls || @types.bitmap_is_valid(lvalid, li) {
                            let lk = ldata[li]
                            if lk >= min_rk && lk <= max_rk {
                              let mut cur = dir_heads[lk - min_rk]
                              while cur >= 0 {
                                matched = true
                                let res = append_match_pair(
                                  ml,
                                  mr,
                                  mcnt,
                                  li,
                                  r_phys[cur],
                                )
                                ml = res.0
                                mr = res.1
                                mcnt = res.2
                                cur = next_link[cur]
                              }
                            }
                          }
                          if !matched && kind == Left {
                            let res = append_match_pair(ml, mr, mcnt, li, -1)
                            ml = res.0
                            mr = res.1
                            mcnt = res.2
                          }
                        }
                        let out_cols = gather_join_out_cols(
                          lb.cols,
                          r_cols_src,
                          ml,
                          mr,
                          mcnt,
                          kind == Inner,
                          needed,
                        )
                        return { len: mcnt, sel: None, cols: out_cols, }
                      }
                    }
                  }
                }

                let cap = next_pow2_cap(rb.len)
                let mask = cap - 1
                let heads = FixedArray::make(cap, -1)
                let next_link = FixedArray::make(rb.len, -1)
                let r_phys = FixedArray::make(rb.len, 0)
                let r_keys_flat = FixedArray::make(rb.len, 0)
                for j in 0..<rb.len {
                  let rj = phys_idx(rb.sel, j)
                  r_phys[j] = rj
                  if !rnulls || @types.bitmap_is_valid(rvalid, rj) {
                    let kv = rdata[rj]
                    r_keys_flat[j] = kv
                    let h = hash_i32_fast(kv) & mask
                    next_link[j] = heads[h]
                    heads[h] = j
                  }
                }
                stats.hash_builds += @types.valid_word_count(rb.len)
                stats.logical_hash_builds += rb.len
                stats.hash_probes += @types.valid_word_count(lb.len)
                stats.logical_hash_probes += lb.len
                if kind == Semi || kind == Anti {
                  let out_sel = FixedArray::make(lb.len, 0)
                  let mut out_cnt = 0
                  for i in 0..<lb.len {
                    let li = phys_idx(lb.sel, i)
                    let mut matched = false
                    if !lnulls || @types.bitmap_is_valid(lvalid, li) {
                      let lk = ldata[li]
                      let mut cur = heads[hash_i32_fast(lk) & mask]
                      while cur >= 0 {
                        if r_keys_flat[cur] == lk {
                          matched = true
                          break
                        }
                        cur = next_link[cur]
                      }
                    }
                    if (kind == Semi && matched) || (kind == Anti && !matched) {
                      out_sel[out_cnt] = li
                      out_cnt += 1
                    }
                  }
                  return { len: out_cnt, sel: Some(out_sel), cols: lb.cols, }
                } else {
                  let init_cap = if lb.len < 32 { 32 } else { lb.len }
                  let mut ml = FixedArray::make(init_cap, 0)
                  let mut mr = FixedArray::make(init_cap, 0)
                  let mut mcnt = 0
                  for i in 0..<lb.len {
                    let li = phys_idx(lb.sel, i)
                    let mut matched = false
                    if !lnulls || @types.bitmap_is_valid(lvalid, li) {
                      let lk = ldata[li]
                      let mut cur = heads[hash_i32_fast(lk) & mask]
                      while cur >= 0 {
                        if r_keys_flat[cur] == lk {
                          matched = true
                          let res = append_match_pair(
                            ml,
                            mr,
                            mcnt,
                            li,
                            r_phys[cur],
                          )
                          ml = res.0
                          mr = res.1
                          mcnt = res.2
                        }
                        cur = next_link[cur]
                      }
                    }
                    if !matched && kind == Left {
                      let res = append_match_pair(ml, mr, mcnt, li, -1)
                      ml = res.0
                      mr = res.1
                      mcnt = res.2
                    }
                  }
                  stats.join_comparisons += @types.valid_word_count(mcnt)
                  stats.logical_join_cmps += mcnt
                  let r_cols_src = if rb.cols.is_empty() {
                    exec_col_plan_empty_schema(right, catalog)
                  } else {
                    rb.cols
                  }
                  let out_cols = gather_join_out_cols(
                    lb.cols,
                    r_cols_src,
                    ml,
                    mr,
                    mcnt,
                    kind == Inner,
                    needed,
                  )
                  return { len: mcnt, sel: None, cols: out_cols, }
                }
              }
              _ => ()
            }
          }
        }
      }
      let fallback = rows_to_batch(
        exec_plan_rows(plan, Map([]), catalog, stats),
      )
      { len: fallback.len, sel: None, cols: fallback.cols, }
    }
    PMergeJoin(
      left~,
      right=PSeqScan(
        table_name=rt_name,
        col_indices=r_cols,
        pushed_preds=r_preds,
        scan_range=Some(rsr),
        ..
      ),
      kind~,
      left_keys=[lk_slot],
      right_keys=[rk_slot],
      key_asc=[true],
      left_arity~,
      residual=None,
      ..
    ) if rsr.base_col == r_cols[rk_slot] && kind != Right && kind != Full =>
      exec_latemat_merge_join(
        cfg,
        plan,
        left,
        left_arity,
        rt_name,
        r_cols,
        r_preds,
        rsr,
        kind,
        lk_slot,
        rk_slot,
        None,
        needed,
        catalog,
        stats,
      )
    PHashAggregate(input~, group_exprs~, aggs~, ..) =>
      match
        exec_latemat_hash_agg(cfg, input, group_exprs, aggs, catalog, stats) {
        Some(sb) => sb
        None => {
          let empty_env : Map[@plan.ColId, @types.Value] = Map([])
          let fb = rows_to_batch(
            exec_plan_rows(plan, empty_env, catalog, stats),
          )
          { len: fb.len, sel: None, cols: fb.cols, }
        }
      }
    PStreamAggregate(input~, group_slots~, aggs~, max_groups~, ..) =>
      match
        exec_latemat_stream_agg(
          cfg, input, group_slots, aggs, max_groups, catalog, stats,
        ) {
        Some(sb) => sb
        None => {
          let empty_env : Map[@plan.ColId, @types.Value] = Map([])
          let fb = rows_to_batch(
            exec_plan_rows(plan, empty_env, catalog, stats),
          )
          { len: fb.len, sel: None, cols: fb.cols, }
        }
      }
    PFilter(input~, pred~, ..) => {
      let in_arity = physical_arity(input)
      let child_needed = clone_or_all_needed(needed, in_arity)
      mark_pexpr_slots(pred, child_needed)
      let sb = exec_latemat_plan(cfg, input, Some(child_needed), catalog, stats)
      if sb.len == 0 {
        return { len: 0, sel: None, cols: [], }
      }
      let fp = compile_fast_col_pred(pred, sb.cols)
      if fp is AlwaysFalse {
        return { len: 0, sel: None, cols: [], }
      }
      let out_sel = FixedArray::make(sb.len, 0)
      let mut out_cnt = 0
      match fp {
        IntCmpConst(slot~, op~, rhs~) =>
          match sb.cols[slot] {
            IntCol(data~, valid~, has_nulls~) => {
              for i in 0..<sb.len {
                let pi = phys_idx(sb.sel, i)
                if (!has_nulls || @types.bitmap_is_valid(valid, pi)) &&
                  eval_int_cmp(op, data[pi], rhs) {
                  out_sel[out_cnt] = pi
                  out_cnt += 1
                }
              }
              if !cfg.late_mat {
                stats.predicate_evals += @types.valid_word_count(sb.len)
              }
              return finalize_scan_batch(
                { len: out_cnt, sel: Some(out_sel), cols: sb.cols, },
                cfg.late_mat,
                stats,
              )
            }
            _ => ()
          }
        FloatCmpConst(slot~, op~, rhs~) =>
          match sb.cols[slot] {
            FloatCol(data~, valid~, has_nulls~) => {
              for i in 0..<sb.len {
                let pi = phys_idx(sb.sel, i)
                if (!has_nulls || @types.bitmap_is_valid(valid, pi)) &&
                  eval_float_cmp(op, data[pi], rhs) {
                  out_sel[out_cnt] = pi
                  out_cnt += 1
                }
              }
              if !cfg.late_mat {
                stats.predicate_evals += @types.valid_word_count(sb.len)
              }
              return finalize_scan_batch(
                { len: out_cnt, sel: Some(out_sel), cols: sb.cols, },
                cfg.late_mat,
                stats,
              )
            }
            _ => ()
          }
        _ => ()
      }
      let rows = sel_batch_to_rows(sb)
      let empty_env : Map[@plan.ColId, @types.Value] = Map([])
      for i in 0..<sb.len {
        if eval_predicate(pred, rows[i], empty_env, catalog, stats) {
          out_sel[out_cnt] = phys_idx(sb.sel, i)
          out_cnt += 1
        }
      }
      finalize_scan_batch(
        { len: out_cnt, sel: Some(out_sel), cols: sb.cols, },
        cfg.late_mat,
        stats,
      )
    }
    PProject(input~, exprs~, ..) => {
      let chain : Array[(Array[@plan.PExpr], FixedArray[Bool]?)] = []
      let mut cur_input = input
      let mut cur_exprs = exprs
      let mut cur_needed = needed
      let mut done = false
      let mut base_sb : SelBatch = { len: 0, sel: None, cols: [], }
      while !done {
        let in_arity = physical_arity(cur_input)
        let child_needed = FixedArray::make(in_arity, false)
        for j in 0..<cur_exprs.length() {
          if slot_is_live(cur_needed, j) {
            mark_pexpr_slots(cur_exprs[j], child_needed)
          }
        }
        chain.push((cur_exprs, cur_needed))
        match cur_input {
          PProject(input=inner_in, exprs=inner_exprs, ..) => {
            cur_input = inner_in
            cur_exprs = inner_exprs
            cur_needed = Some(child_needed)
          }
          _ => {
            base_sb = exec_latemat_plan(
              cfg,
              cur_input,
              Some(child_needed),
              catalog,
              stats,
            )
            done = true
          }
        }
      }
      let mut out_sb = base_sb
      for i in 0..<chain.length() {
        let pair = chain[chain.length() - 1 - i]
        out_sb = project_sel_batch(out_sb, pair.0, pair.1, cfg, catalog, stats)
      }
      out_sb
    }
    PLimit(
      input=PProject(
        input=PSort(input=sort_child, items~, cost=sc),
        exprs~,
        cost=pc,
      ),
      limit=Some(lim),
      offset~,
      cost=lc,
    ) if lim >= 0 && offset >= 0 => {
      let mut proj_all_slots = true
      for pe in exprs {
        if !(pe is PSlot(_)) {
          proj_all_slots = false
          break
        }
      }
      if proj_all_slots {
        let pushed : @plan.PhysicalPlan = PProject(
          input=PLimit(
            input=PSort(input=sort_child, items~, cost=sc),
            limit=Some(lim),
            offset~,
            cost=lc,
          ),
          exprs~,
          cost=pc,
        )
        return exec_latemat_plan(cfg, pushed, needed, catalog, stats)
      }
      let sb = exec_latemat_plan(
        cfg,
        PProject(
          input=PSort(input=sort_child, items~, cost=sc),
          exprs~,
          cost=pc,
        ),
        needed,
        catalog,
        stats,
      )
      let start = if offset > sb.len { sb.len } else { offset }
      let out_n = @verified.topk_slice_bounds_safe(sb.len, offset, lim)
      let out_sel = FixedArray::make(out_n, 0)
      for i in 0..<out_n {
        out_sel[i] = phys_idx(sb.sel, start + i)
      }
      { len: out_n, sel: Some(out_sel), cols: sb.cols, }
    }
    PLimit(
      input=PSort(input=sort_child, items~, ..),
      limit=Some(lim),
      offset~,
      ..
    ) if lim >= 0 && offset >= 0 => {
      let in_arity = physical_arity(sort_child)
      let child_needed = clone_or_all_needed(needed, in_arity)
      for it in items {
        mark_pexpr_slots(it.expr, child_needed)
      }
      let sb = exec_latemat_plan(
        cfg,
        sort_child,
        Some(child_needed),
        catalog,
        stats,
      )
      if sb.len == 0 || lim == 0 {
        return { len: 0, sel: None, cols: [], }
      }
      let out_len = @verified.topk_slice_bounds_safe(sb.len, offset, lim)
      if out_len <= 0 {
        return { len: 0, sel: None, cols: [], }
      }
      let mut all_slots = true
      let slots : Array[Int32] = []
      for it in items {
        match it.expr {
          PSlot(s) => slots.push(s)
          _ => all_slots = false
        }
      }
      if all_slots {
        let out_sel = topk_select_slots(
          sb.cols,
          slots,
          items,
          sb.sel,
          sb.len,
          offset,
          lim,
        )
        stats.sort_comparisons += @types.valid_word_count(sb.len)
        stats.logical_sort_cmps += sb.len
        return { len: out_len, sel: Some(out_sel), cols: sb.cols, }
      }
      let fb = rows_to_batch(exec_plan_rows(plan, Map([]), catalog, stats))
      { len: fb.len, sel: None, cols: fb.cols, }
    }
    PSort(input~, items~, ..) => {
      let in_arity = physical_arity(input)
      let child_needed = clone_or_all_needed(needed, in_arity)
      for it in items {
        mark_pexpr_slots(it.expr, child_needed)
      }
      let sb = exec_latemat_plan(cfg, input, Some(child_needed), catalog, stats)
      if sb.len <= 1 {
        return sb
      }
      let mut all_slots = true
      let slots : Array[Int32] = []
      for it in items {
        match it.expr {
          PSlot(s) => slots.push(s)
          _ => all_slots = false
        }
      }
      if all_slots {
        let out_sel = topk_sort_sel_phys(sb.sel, sb.len, (pa, pb) => {
          cmp_multi_slots(sb.cols, slots, items, pa, pb)
        })
        stats.sort_comparisons += @types.valid_word_count(sb.len)
        stats.logical_sort_cmps += sb.len
        return { len: sb.len, sel: Some(out_sel), cols: sb.cols, }
      }
      let fb = rows_to_batch(exec_plan_rows(plan, Map([]), catalog, stats))
      { len: fb.len, sel: None, cols: fb.cols, }
    }
    PLimit(input~, limit~, offset~, ..) => {
      let sb = exec_latemat_plan(cfg, input, needed, catalog, stats)
      if sb.len == 0 {
        return sb
      }
      let ng = sb.len
      let start = if offset < 0 { 0 } else if offset > ng { ng } else { offset }
      let out_len = match limit {
        Some(lim) => @verified.topk_slice_bounds_safe(ng, offset, lim)
        None => ng - start
      }
      if start == 0 && out_len == ng {
        return sb
      }
      let out_sel = FixedArray::make(out_len, 0)
      for i in 0..<out_len {
        out_sel[i] = phys_idx(sb.sel, start + i)
      }
      { len: out_len, sel: Some(out_sel), cols: sb.cols, }
    }
    PWindow(..) => {
      let fb = rows_to_batch(exec_plan_rows(plan, Map([]), catalog, stats))
      { len: fb.len, sel: None, cols: fb.cols, }
    }
    _ => {
      let fb = rows_to_batch(exec_plan_rows(plan, Map([]), catalog, stats))
      { len: fb.len, sel: None, cols: fb.cols, }
    }
  }
}

///|
fn cmp_multi_slots(
  cols : Array[@types.ColVec],
  slots : Array[Int32],
  items : Array[@plan.PSortItem],
  pa : Int32,
  pb : Int32,
) -> Int32 {
  for k in 0..<slots.length() {
    let c = cmp_col_cells(cols[slots[k]], pa, pb, items[k].asc)
    if c != 0 {
      return c
    }
  }
  0
}

///|
fn exec_latemat_merge_join(
  cfg : LatematCfg,
  orig_plan : @plan.PhysicalPlan,
  left : @plan.PhysicalPlan,
  left_arity : Int32,
  rt_name : String,
  r_cols : Array[Int32],
  r_preds : Array[@plan.PExpr],
  rsr : @plan.ClusteredScanRange,
  kind : @sql.JoinKind,
  lk_slot : Int32,
  rk_slot : Int32,
  max_groups : Int32?,
  needed : FixedArray[Bool]?,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> SelBatch raise @types.SqlOptError {
  let l_needed = FixedArray::make(left_arity, false)
  if lk_slot >= 0 && lk_slot < left_arity {
    l_needed[lk_slot] = true
  }
  for s in 0..<left_arity {
    if slot_is_live(needed, s) {
      l_needed[s] = true
    }
  }
  let _ = rk_slot
  let rtbl = match catalog.get_table(rt_name) {
    Some(t) => t
    None => raise @types.ExecError("Table not found: " + rt_name)
  }
  let rct = rtbl.ensure_col_store()
  let rk_data = match rct.cols[rsr.base_col] {
    IntCol(data~, ..) => data
    _ => {
      let fb = rows_to_batch(exec_plan_rows(orig_plan, Map([]), catalog, stats))
      return { len: fb.len, sel: None, cols: fb.cols, }
    }
  }
  let (r_start, r_end) = compute_col_scan_bounds(rtbl, rct, Some(rsr))
  let r_proj_cols : Array[@types.ColVec] = []
  let r_col_types : Array[@types.DataType] = Array(capacity=r_cols.length())
  for ci in r_cols {
    r_proj_cols.push(rct.cols[ci])
    r_col_types.push(rtbl.columns[ci].col_type)
  }
  let r_fast_preds : Array[FastColPred] = []
  for p in r_preds {
    r_fast_preds.push(
      compile_fast_col_pred(p, r_proj_cols, col_types=Some(r_col_types)),
    )
  }

  let lb = match (max_groups, left) {
    (
      Some(mg),
      PSeqScan(
        table_name=lt_name,
        col_indices=l_cols,
        pushed_preds=[],
        scan_range=lsr,
        ..
      ),
    ) =>
      match catalog.get_table(lt_name) {
        Some(ltbl) => {
          let lct = ltbl.ensure_col_store()
          let (ls, le) = compute_col_scan_bounds(ltbl, lct, lsr)
          let mut cap_e = le
          if kind == Left && ls + mg + 1 < le {
            let l_base = l_cols[lk_slot]
            if lct.sorted_asc[l_base] {
              match lct.cols[l_base] {
                IntCol(data=kd, has_nulls=false, ..) => {
                  let mut unique_prefix = true
                  let probe_end = ls + mg + 1
                  for r in (ls + 1)..<probe_end {
                    if kd[r] <= kd[r - 1] {
                      unique_prefix = false
                      break
                    }
                  }
                  if unique_prefix {
                    cap_e = probe_end
                  }
                }
                _ => ()
              }
            }
          }
          exec_latemat_scan_range(
            cfg,
            ltbl,
            lct,
            l_cols,
            [],
            ls,
            cap_e,
            catalog,
            stats,
          )
        }
        None => exec_latemat_plan(cfg, left, Some(l_needed), catalog, stats)
      }
    _ => exec_latemat_plan(cfg, left, Some(l_needed), catalog, stats)
  }
  if lb.len == 0 {
    return { len: 0, sel: None, cols: [], }
  }
  let (lk_data, lk_valid, lk_nulls) = match lb.cols[lk_slot] {
    IntCol(data~, valid~, has_nulls~) => (data, valid, has_nulls)
    _ => {
      let fb = rows_to_batch(exec_plan_rows(orig_plan, Map([]), catalog, stats))
      return { len: fb.len, sel: None, cols: fb.cols, }
    }
  }

  let rncols = r_cols.length()
  if kind == Semi || kind == Anti {
    let out_sel = FixedArray::make(lb.len, 0)
    let mut out_cnt = 0
    let mut cur_r_lo = r_start
    let mut has_cached = false
    let mut cached_k = 0
    let mut cached_hit = false
    let mut emitted_groups = 0
    let mut has_last_em = false
    let mut last_em_k = 0
    for i in 0..<lb.len {
      let li = phys_idx(lb.sel, i)
      if lk_nulls && !@types.bitmap_is_valid(lk_valid, li) {
        if kind == Anti {
          out_sel[out_cnt] = li
          out_cnt += 1
        }
        continue
      }
      let lkv = lk_data[li]
      if !has_cached || cached_k != lkv {
        cached_hit = false
        let (r_lo_cand, r_hi_cand, used_csr) = match
          (if cfg.zonemap_csr { rct.csr } else { None }) {
          Some(csr) if csr.col_idx == rsr.base_col =>
            if lkv < csr.min_key || lkv > csr.max_key {
              (0, 0, true)
            } else {
              let kd = lkv - csr.min_key
              let s = if csr.offsets[kd] < r_start {
                r_start
              } else {
                csr.offsets[kd]
              }
              let e = if csr.offsets[kd + 1] > r_end {
                r_end
              } else {
                csr.offsets[kd + 1]
              }
              (s, e, true)
            }
          _ => (cur_r_lo, r_end, false)
        }
        if used_csr {
          for r_idx in r_lo_cand..<r_hi_cand {
            if eval_fast_preds_row(
                r_fast_preds, r_proj_cols, rtbl, r_cols, rncols, catalog, stats,
                r_idx,
              ) {
              cached_hit = true
              break
            }
          }
        } else if cur_r_lo < r_end {
          let m_lo = gallop_lower_bound_int(rk_data, cur_r_lo, r_end, lkv)
          let mut r_idx = m_lo
          while r_idx < r_end && rk_data[r_idx] == lkv {
            let pass = eval_fast_preds_row(
              r_fast_preds, r_proj_cols, rtbl, r_cols, rncols, catalog, stats, r_idx,
            )
            r_idx += 1
            if pass {
              cached_hit = true
              break
            }
          }
          cur_r_lo = m_lo
        }
        has_cached = true
        cached_k = lkv
      }
      let emit = (kind == Semi && cached_hit) || (kind == Anti && !cached_hit)
      if emit {
        match max_groups {
          Some(mg) =>
            if !has_last_em || last_em_k != lkv {
              if mg > 0 && emitted_groups >= mg {
                break
              }
              emitted_groups += 1
              has_last_em = true
              last_em_k = lkv
            }
          None => ()
        }
        out_sel[out_cnt] = li
        out_cnt += 1
      }
    }
    stats.rows_scanned += @types.valid_word_count(out_cnt + 1)
    return { len: out_cnt, sel: Some(out_sel), cols: lb.cols, }
  }

  let init_cap = if lb.len < 32 { 32 } else { lb.len * 2 }
  let mut ml = FixedArray::make(init_cap, 0)
  let mut mr = FixedArray::make(init_cap, 0)
  let mut mcnt = 0
  let mut cur_r_lo = r_start
  let mut has_cached = false
  let mut cached_k = 0
  let cached_r_idxs : Array[Int32] = []
  let mut emitted_groups = 0
  let mut has_last_em = false
  let mut last_em_k = 0
  let single_mj_int : (FixedArray[Int32], Bool, @sql.BinOp, Int32)? = if r_fast_preds.length() ==
    1 {
    match r_fast_preds[0] {
      IntCmpConst(slot=ps, op=pop, rhs=prhs) =>
        match r_proj_cols[ps] {
          IntCol(data=pda, has_nulls=pn, ..) => Some((pda, pn, pop, prhs))
          _ => None
        }
      _ => None
    }
  } else {
    None
  }
  let single_mj_flt : (FixedArray[Double], Bool, @sql.BinOp, Double)? = if r_fast_preds.length() ==
    1 {
    match r_fast_preds[0] {
      FloatCmpConst(slot=ps, op=pop, rhs=prhs) =>
        match r_proj_cols[ps] {
          FloatCol(data=pda, has_nulls=pn, ..) => Some((pda, pn, pop, prhs))
          _ => None
        }
      _ => None
    }
  } else {
    None
  }
  for i in 0..<lb.len {
    let li = phys_idx(lb.sel, i)
    if lk_nulls && !@types.bitmap_is_valid(lk_valid, li) {
      if kind == Left {
        let res = append_match_pair(ml, mr, mcnt, li, -1)
        ml = res.0
        mr = res.1
        mcnt = res.2
      }
      continue
    }
    let lkv = lk_data[li]
    if !has_cached || cached_k != lkv {
      cached_r_idxs.clear()
      let (r_lo_cand, r_hi_cand, used_csr) = match
        (if cfg.zonemap_csr { rct.csr } else { None }) {
        Some(csr) if csr.col_idx == rsr.base_col =>
          if lkv < csr.min_key || lkv > csr.max_key {
            (0, 0, true)
          } else {
            let kd = lkv - csr.min_key
            let s = if csr.offsets[kd] < r_start {
              r_start
            } else {
              csr.offsets[kd]
            }
            let e = if csr.offsets[kd + 1] > r_end {
              r_end
            } else {
              csr.offsets[kd + 1]
            }
            (s, e, true)
          }
        _ => (cur_r_lo, r_end, false)
      }
      if used_csr {
        if r_fast_preds.is_empty() {
          for r_idx in r_lo_cand..<r_hi_cand {
            cached_r_idxs.push(r_idx)
          }
        } else {
          match (single_mj_int, single_mj_flt) {
            (Some((pda, pn, pop, prhs)), _) if !pn =>
              for r_idx in r_lo_cand..<r_hi_cand {
                if eval_int_cmp(pop, pda[r_idx], prhs) {
                  cached_r_idxs.push(r_idx)
                }
              }
            (_, Some((pda, pn, pop, prhs))) if !pn =>
              for r_idx in r_lo_cand..<r_hi_cand {
                if eval_float_cmp(pop, pda[r_idx], prhs) {
                  cached_r_idxs.push(r_idx)
                }
              }
            _ =>
              for r_idx in r_lo_cand..<r_hi_cand {
                if eval_fast_preds_row(
                    r_fast_preds, r_proj_cols, rtbl, r_cols, rncols, catalog, stats,
                    r_idx,
                  ) {
                  cached_r_idxs.push(r_idx)
                }
              }
          }
        }
      } else if cur_r_lo < r_end {
        let m_lo = gallop_lower_bound_int(rk_data, cur_r_lo, r_end, lkv)
        let mut r_idx = m_lo
        while r_idx < r_end && rk_data[r_idx] == lkv {
          let pass = r_fast_preds.is_empty() ||
            eval_fast_preds_row(
              r_fast_preds, r_proj_cols, rtbl, r_cols, rncols, catalog, stats, r_idx,
            )
          r_idx += 1
          if pass {
            cached_r_idxs.push(r_idx - 1)
          }
        }
        cur_r_lo = r_idx
      }
      has_cached = true
      cached_k = lkv
    }
    if !cached_r_idxs.is_empty() {
      match max_groups {
        Some(mg) =>
          if !has_last_em || last_em_k != lkv {
            if mg > 0 && emitted_groups >= mg {
              break
            }
            emitted_groups += 1
            has_last_em = true
            last_em_k = lkv
          }
        None => ()
      }
      for r_idx in cached_r_idxs {
        let res = append_match_pair(ml, mr, mcnt, li, r_idx)
        ml = res.0
        mr = res.1
        mcnt = res.2
      }
    } else if kind == Left {
      match max_groups {
        Some(mg) =>
          if !has_last_em || last_em_k != lkv {
            if mg > 0 && emitted_groups >= mg {
              break
            }
            emitted_groups += 1
            has_last_em = true
            last_em_k = lkv
          }
        None => ()
      }
      let res = append_match_pair(ml, mr, mcnt, li, -1)
      ml = res.0
      mr = res.1
      mcnt = res.2
    }
  }
  stats.rows_scanned += @types.valid_word_count(mcnt + 1)
  stats.logical_rows_scanned += mcnt
  if !cfg.late_mat {
    stats.join_comparisons += @types.valid_word_count(mcnt)
    stats.logical_join_cmps += mcnt
  }
  let out_cols = gather_join_out_cols(
    lb.cols,
    r_proj_cols,
    ml,
    mr,
    mcnt,
    kind == Inner,
    needed,
  )
  { len: mcnt, sel: None, cols: out_cols, }
}

///|
fn exec_latemat_hash_agg(
  cfg : LatematCfg,
  input : @plan.PhysicalPlan,
  group_exprs : Array[@plan.PExpr],
  aggs : Array[@plan.PAggSpec],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> SelBatch? raise @types.SqlOptError {
  for ag in aggs {
    if ag.distinct || ag.func == Min || ag.func == Max {
      return None
    }
  }
  let ng = group_exprs.length()
  if ng == 0 || ng > 2 {
    return None
  }
  let gslots : Array[Int32] = []
  for ge in group_exprs {
    match ge {
      PSlot(s) => gslots.push(s)
      _ => return None
    }
  }
  let in_arity = physical_arity(input)
  let child_needed = FixedArray::make(in_arity, false)
  for gs in gslots {
    if gs >= 0 && gs < in_arity {
      child_needed[gs] = true
    }
  }
  for ag in aggs {
    match ag.arg {
      Some(ae) => mark_pexpr_slots(ae, child_needed)
      None => ()
    }
  }
  let sb = exec_latemat_plan(cfg, input, Some(child_needed), catalog, stats)
  if sb.len == 0 {
    return Some({ len: 0, sel: None, cols: [], })
  }

  let naggs = aggs.length()
  let fused_args : Array[FusedNumExpr?] = []
  for ag in aggs {
    match ag.func {
      CountStar => fused_args.push(None)
      Count =>
        match ag.arg {
          Some(PSlot(_)) => fused_args.push(None)
          _ => return None
        }
      Sum | Avg =>
        match ag.arg {
          Some(ae) =>
            match compile_fused_num_expr(ae, sb.cols) {
              Some(fe) => fused_args.push(Some(fe))
              None => return None
            }
          None => return None
        }
      _ => return None
    }
  }

  let row_gid = FixedArray::make(sb.len, 0)
  let has_sel = sb.sel is Some(_)
  let row_phys = if has_sel {
    FixedArray::make(sb.len, 0)
  } else {
    FixedArray::make(0, 0)
  }
  let group_first_phys = FixedArray::make(sb.len, 0)
  let mut num_g = 0

  if ng == 1 {
    match sb.cols[gslots[0]] {
      StrCol(dict_ids~, dict_vals~, valid~, has_nulls~, ..) if dict_vals.length() <=
        1024 => {
        let dlen = dict_vals.length()
        let dir_map = FixedArray::make(dlen + 1, -1)
        for r in 0..<sb.len {
          let pr = phys_idx(sb.sel, r)
          if has_sel {
            row_phys[r] = pr
          }
          let did = if has_nulls && !@types.bitmap_is_valid(valid, pr) {
            dlen
          } else {
            dict_ids[pr]
          }
          let mut gid = dir_map[did]
          if gid < 0 {
            gid = num_g
            dir_map[did] = gid
            group_first_phys[num_g] = pr
            num_g += 1
          }
          row_gid[r] = gid
        }
      }
      IntCol(data~, valid~, has_nulls~) => {
        let cap = next_pow2_cap(sb.len)
        let mask = cap - 1
        let ht_keys = FixedArray::make(cap, 0L)
        let ht_gids = FixedArray::make(cap, -1)
        let null_sentinel = 0x7fffffffffffffffL
        let mut has_last = false
        let mut last_packed = 0L
        let mut last_gid = 0
        for r in 0..<sb.len {
          let pr = phys_idx(sb.sel, r)
          if has_sel {
            row_phys[r] = pr
          }
          let packed = if has_nulls && !@types.bitmap_is_valid(valid, pr) {
            null_sentinel
          } else {
            data[pr].to_int64()
          }
          if has_last && packed == last_packed {
            row_gid[r] = last_gid
            continue
          }
          let mut pos = (packed.to_int() * 0x9e3779b1) & mask
          while true {
            let g = ht_gids[pos]
            if g < 0 {
              let ngid = num_g
              ht_keys[pos] = packed
              ht_gids[pos] = ngid
              group_first_phys[num_g] = pr
              num_g += 1
              row_gid[r] = ngid
              has_last = true
              last_packed = packed
              last_gid = ngid
              break
            } else if ht_keys[pos] == packed {
              row_gid[r] = g
              has_last = true
              last_packed = packed
              last_gid = g
              break
            }
            pos = (pos + 1) & mask
          }
        }
      }
      _ => return None
    }
  } else {
    match (sb.cols[gslots[0]], sb.cols[gslots[1]]) {
      (
        IntCol(data=d0, valid=v0, has_nulls=n0),
        IntCol(data=d1, valid=v1, has_nulls=n1),
      ) if !n0 && !n1 => {
        let _ = (v0, v1)
        let cap = next_pow2_cap(sb.len)
        let mask = cap - 1
        let ht_keys = FixedArray::make(cap, 0UL)
        let ht_gids = FixedArray::make(cap, -1)
        let mut has_last = false
        let mut last_packed = 0UL
        let mut last_gid = 0
        for r in 0..<sb.len {
          let pr = phys_idx(sb.sel, r)
          if has_sel {
            row_phys[r] = pr
          }
          let u0 = d0[pr].reinterpret_as_uint().to_uint64()
          let u1 = d1[pr].reinterpret_as_uint().to_uint64()
          let packed = (u0 << 32) | u1
          if has_last && packed == last_packed {
            row_gid[r] = last_gid
            continue
          }
          let mut pos = ((packed ^ (packed >> 32)).to_uint() * 0x85ebca6bU).reinterpret_as_int() &
            mask
          while true {
            let g = ht_gids[pos]
            if g < 0 {
              let ngid = num_g
              ht_keys[pos] = packed
              ht_gids[pos] = ngid
              group_first_phys[num_g] = pr
              num_g += 1
              row_gid[r] = ngid
              has_last = true
              last_packed = packed
              last_gid = ngid
              break
            } else if ht_keys[pos] == packed {
              row_gid[r] = g
              has_last = true
              last_packed = packed
              last_gid = g
              break
            }
            pos = (pos + 1) & mask
          }
        }
      }
      _ => return None
    }
  }

  stats.hash_builds += @types.valid_word_count(num_g)
  stats.logical_hash_builds += num_g
  stats.hash_probes += @types.valid_word_count(sb.len)
  stats.logical_hash_probes += sb.len
  let out_cols : Array[@types.ColVec] = []
  for gs in gslots {
    out_cols.push(gather_sel_nonnull(sb.cols[gs], group_first_phys, num_g))
  }
  let gwords = @types.valid_word_count(num_g)
  for a in 0..<naggs {
    let spec = aggs[a]
    match spec.func {
      CountStar => {
        let cnts = FixedArray::make(num_g, 0)
        for r in 0..<sb.len {
          cnts[row_gid[r]] += 1
        }
        out_cols.push(
          IntCol(
            data=cnts,
            valid=FixedArray::make(gwords, 0xffffffffffffffffUL),
            has_nulls=false,
          ),
        )
      }
      Count =>
        match spec.arg {
          Some(PSlot(cs_slot)) => {
            let cnts = FixedArray::make(num_g, 0)
            let ccol = sb.cols[cs_slot]
            if has_sel {
              for r in 0..<sb.len {
                if ccol.is_valid(row_phys[r]) {
                  cnts[row_gid[r]] += 1
                }
              }
            } else {
              for r in 0..<sb.len {
                if ccol.is_valid(r) {
                  cnts[row_gid[r]] += 1
                }
              }
            }
            out_cols.push(
              IntCol(
                data=cnts,
                valid=FixedArray::make(gwords, 0xffffffffffffffffUL),
                has_nulls=false,
              ),
            )
          }
          _ => return None
        }
      Sum | Avg =>
        match fused_args[a] {
          Some(fe) => {
            let sums = FixedArray::make(num_g, 0.0)
            let cnts = FixedArray::make(num_g, 0)
            if !fe.can_be_null() {
              if has_sel {
                for r in 0..<sb.len {
                  let g = row_gid[r]
                  sums[g] += eval_fused_nonnull(fe, row_phys[r])
                  cnts[g] += 1
                }
              } else {
                for r in 0..<sb.len {
                  let g = row_gid[r]
                  sums[g] += eval_fused_nonnull(fe, r)
                  cnts[g] += 1
                }
              }
            } else if has_sel {
              for r in 0..<sb.len {
                let (fv, ok) = eval_fused_checked(fe, row_phys[r])
                if ok {
                  let g = row_gid[r]
                  sums[g] += fv
                  cnts[g] += 1
                }
              }
            } else {
              for r in 0..<sb.len {
                let (fv, ok) = eval_fused_checked(fe, r)
                if ok {
                  let g = row_gid[r]
                  sums[g] += fv
                  cnts[g] += 1
                }
              }
            }
            let gv = FixedArray::make(gwords, 0UL)
            let mut gn = false
            if spec.func == Avg {
              for g in 0..<num_g {
                if cnts[g] > 0 {
                  sums[g] = sums[g] / cnts[g].to_double()
                  set_valid_bit(gv, g)
                } else {
                  gn = true
                }
              }
              out_cols.push(FloatCol(data=sums, valid=gv, has_nulls=gn))
            } else if fe.is_int_type() {
              let isums = FixedArray::make(num_g, 0)
              for g in 0..<num_g {
                if cnts[g] > 0 {
                  isums[g] = sums[g].to_int()
                  set_valid_bit(gv, g)
                } else {
                  gn = true
                }
              }
              out_cols.push(IntCol(data=isums, valid=gv, has_nulls=gn))
            } else {
              for g in 0..<num_g {
                if cnts[g] > 0 {
                  set_valid_bit(gv, g)
                } else {
                  gn = true
                }
              }
              out_cols.push(FloatCol(data=sums, valid=gv, has_nulls=gn))
            }
          }
          None => return None
        }
      _ => return None
    }
  }
  if !cfg.late_mat {
    stats.tuples_evaluated += gwords
  }
  Some({ len: num_g, sel: None, cols: out_cols, })
}

///|
fn exec_latemat_stream_agg(
  cfg : LatematCfg,
  input : @plan.PhysicalPlan,
  group_slots : Array[Int32],
  aggs : Array[@plan.PAggSpec],
  max_groups : Int32?,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> SelBatch? raise @types.SqlOptError {
  if group_slots.length() != 1 {
    return None
  }
  for ag in aggs {
    if ag.distinct || ag.func == Min || ag.func == Max {
      return None
    }
  }
  let gslot = group_slots[0]
  let in_arity = physical_arity(input)
  let child_needed = FixedArray::make(in_arity, false)
  if gslot >= 0 && gslot < in_arity {
    child_needed[gslot] = true
  }
  for ag in aggs {
    match ag.arg {
      Some(ae) => mark_pexpr_slots(ae, child_needed)
      None => ()
    }
  }
  let sb = match (max_groups, input) {
    (
      Some(mg),
      PMergeJoin(
        left~,
        right=PSeqScan(
          table_name=rt_name,
          col_indices=r_cols,
          pushed_preds=r_preds,
          scan_range=Some(rsr),
          ..
        ),
        kind~,
        left_keys=[lk_slot],
        right_keys=[rk_slot],
        key_asc=[true],
        left_arity~,
        residual=None,
        ..
      ),
    ) if lk_slot == gslot &&
      rsr.base_col == r_cols[rk_slot] &&
      kind != Right &&
      kind != Full =>
      exec_latemat_merge_join(
        cfg,
        input,
        left,
        left_arity,
        rt_name,
        r_cols,
        r_preds,
        rsr,
        kind,
        lk_slot,
        rk_slot,
        Some(mg),
        Some(child_needed),
        catalog,
        stats,
      )
    _ => exec_latemat_plan(cfg, input, Some(child_needed), catalog, stats)
  }
  if sb.len == 0 {
    return Some({ len: 0, sel: None, cols: [], })
  }
  let gdata = match sb.cols[gslot] {
    IntCol(data~, has_nulls~, ..) if !has_nulls => data
    _ => return None
  }

  let naggs = aggs.length()
  let fused_args : Array[FusedNumExpr?] = []
  for ag in aggs {
    match ag.func {
      CountStar | Count => fused_args.push(None)
      Sum | Avg =>
        match ag.arg {
          Some(ae) =>
            match compile_fused_num_expr(ae, sb.cols) {
              Some(fe) => fused_args.push(Some(fe))
              None => return None
            }
          None => return None
        }
      _ => return None
    }
  }

  let row_gid = FixedArray::make(sb.len, 0)
  let row_phys = FixedArray::make(sb.len, 0)
  let group_first_phys = FixedArray::make(sb.len, 0)
  let p0 = phys_idx(sb.sel, 0)
  row_phys[0] = p0
  group_first_phys[0] = p0
  let mut cur_k = gdata[p0]
  let mut cur_g = 0
  let mut active_rows = sb.len
  for r in 1..<sb.len {
    let pr = phys_idx(sb.sel, r)
    let kv = gdata[pr]
    if kv != cur_k {
      match max_groups {
        Some(mg) if mg > 0 && cur_g + 1 >= mg => {
          active_rows = r
          break
        }
        _ => ()
      }
      cur_k = kv
      cur_g += 1
      group_first_phys[cur_g] = pr
    }
    row_phys[r] = pr
    row_gid[r] = cur_g
  }

  let num_g = cur_g + 1
  let gwords = @types.valid_word_count(num_g)
  let out_cols : Array[@types.ColVec] = [
    gather_sel_nonnull(sb.cols[gslot], group_first_phys, num_g),
  ]
  for a in 0..<naggs {
    let spec = aggs[a]
    match spec.func {
      CountStar => {
        let cnts = FixedArray::make(num_g, 0)
        for r in 0..<active_rows {
          cnts[row_gid[r]] += 1
        }
        out_cols.push(
          IntCol(
            data=cnts,
            valid=FixedArray::make(gwords, 0xffffffffffffffffUL),
            has_nulls=false,
          ),
        )
      }
      Count =>
        match spec.arg {
          Some(PSlot(cs_slot)) => {
            let cnts = FixedArray::make(num_g, 0)
            let ccol = sb.cols[cs_slot]
            for r in 0..<active_rows {
              if ccol.is_valid(row_phys[r]) {
                cnts[row_gid[r]] += 1
              }
            }
            out_cols.push(
              IntCol(
                data=cnts,
                valid=FixedArray::make(gwords, 0xffffffffffffffffUL),
                has_nulls=false,
              ),
            )
          }
          _ => return None
        }
      Sum | Avg =>
        match fused_args[a] {
          Some(fe) => {
            let sums = FixedArray::make(num_g, 0.0)
            let cnts = FixedArray::make(num_g, 0)
            if !fe.can_be_null() {
              for r in 0..<active_rows {
                let g = row_gid[r]
                sums[g] += eval_fused_nonnull(fe, row_phys[r])
                cnts[g] += 1
              }
            } else {
              for r in 0..<active_rows {
                let (fv, ok) = eval_fused_checked(fe, row_phys[r])
                if ok {
                  let g = row_gid[r]
                  sums[g] += fv
                  cnts[g] += 1
                }
              }
            }
            let gv = FixedArray::make(gwords, 0UL)
            let mut gn = false
            if spec.func == Avg {
              for g in 0..<num_g {
                if cnts[g] > 0 {
                  sums[g] = sums[g] / cnts[g].to_double()
                  set_valid_bit(gv, g)
                } else {
                  gn = true
                }
              }
              out_cols.push(FloatCol(data=sums, valid=gv, has_nulls=gn))
            } else if fe.is_int_type() {
              let isums = FixedArray::make(num_g, 0)
              for g in 0..<num_g {
                if cnts[g] > 0 {
                  isums[g] = sums[g].to_int()
                  set_valid_bit(gv, g)
                } else {
                  gn = true
                }
              }
              out_cols.push(IntCol(data=isums, valid=gv, has_nulls=gn))
            } else {
              for g in 0..<num_g {
                if cnts[g] > 0 {
                  set_valid_bit(gv, g)
                } else {
                  gn = true
                }
              }
              out_cols.push(FloatCol(data=sums, valid=gv, has_nulls=gn))
            }
          }
          None => return None
        }
      _ => return None
    }
  }
  if !cfg.late_mat {
    stats.tuples_evaluated += gwords
  }
  Some({ len: num_g, sel: None, cols: out_cols, })
}

///|
/// Execute an `O6_LateMat` physical plan with SelectionVector late materialization,
/// ZoneMaps, Bentley-Yao galloping, and in-register fused aggregation kernels.
fn execute_latemat_physical_cfg(
  plan : @plan.PhysicalPlan,
  out_names : Array[String],
  catalog : @types.Catalog,
  cfg : LatematCfg,
) -> @types.QueryResult raise @types.SqlOptError {
  let stats = @types.ExecStats::new()
  let sb = exec_latemat_plan(cfg, plan, None, catalog, stats)
  let rows = sel_batch_to_rows(sb)
  stats.output_rows = rows.length()
  { columns: out_names, rows, stats, }
}

///|
/// Execute an `O6_LateMat` physical plan with SelectionVector late materialization,
/// ZoneMaps, Bentley-Yao galloping, and in-register fused aggregation kernels.
pub fn execute_latemat_physical(
  plan : @plan.PhysicalPlan,
  out_names : Array[String],
  catalog : @types.Catalog,
) -> @types.QueryResult raise @types.SqlOptError {
  execute_latemat_physical_cfg(plan, out_names, catalog, {
    zonemap_csr: true,
    late_mat: true,
  })
}
