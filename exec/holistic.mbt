///|
/// Round 7 (`O7_HolisticFusion`): Plan-Time Compiled Zero-Closure Push-Based Pipeline Engine
/// - Executes data-free `@plan.HolisticProgram` IR compiled once at plan time (`O(1)` catalog bind).
/// - ZoneMap-guided 1-pass direct builds for `DirFilter`, `DirMap1`, and `Semi`/`Anti` 64-bit bitsets.
/// - `LEFT JOIN` value-dead `COUNT(NOT NULL)` collapse (`DirChain -> DirFilter`).
/// - Commutative step hoisting + hoisted & non-hoisted `LProbeCSR` 2/3-step unpacked loops.
/// - Direct dictionary-ID indexed aggregation (`GStrDictDirect`) with zero-hash inner loops.
/// - Unboxed group-ID sorting & Top-K slicing before `Value` row materialization.

///|
priv enum HBoundPred {
  BPAlwaysFalse
  BPIntConst(
    data~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    base_col~ : Int32,
    op~ : @sql.BinOp,
    rhs~ : Int32,
  )
  BPFloatConst(
    data~ : FixedArray[Double],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    base_col~ : Int32,
    op~ : @sql.BinOp,
    rhs~ : Double,
  )
  BPStrEq(
    dict_ids~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    base_col~ : Int32,
    dict_id~ : Int32,
  )
  BPStrNe(
    dict_ids~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    base_col~ : Int32,
    dict_id~ : Int32,
  )
  BPStrCmp(
    dict_ids~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    base_col~ : Int32,
    is_lt~ : Bool,
    threshold_did~ : Int32,
  )
  BPIntColCmp(
    ldata~ : FixedArray[Int32],
    lvalid~ : FixedArray[UInt64],
    lnulls~ : Bool,
    rdata~ : FixedArray[Int32],
    rvalid~ : FixedArray[UInt64],
    rnulls~ : Bool,
    op~ : @sql.BinOp,
  )
  BPColIsNull(valid~ : FixedArray[UInt64], has_nulls~ : Bool)
  BPColIsNotNull(valid~ : FixedArray[UInt64], has_nulls~ : Bool)
  BPInSet(
    base_col~ : Int32,
    has_unknown~ : Bool,
    negated~ : Bool,
    set~ : InSetRepr,
  )
  BPFallback(expr~ : @plan.PExpr)
}

///|
priv struct HLeafBound {
  leaf_id : Int32
  tbl : @types.Table
  ct : @types.ColTable
  col_indices : FixedArray[Int32]
  s0 : Int32
  e0 : Int32
  preds : Array[HBoundPred]
  always_false : Bool
}

///|
priv struct HKeyRangeFilter {
  base_col : Int32
  min_k : Int32
  max_k : Int32
}

///|
priv enum HBuiltLookup {
  EmptyLookup
  DirFilter(
    base_k~ : Int32,
    min_k~ : Int32,
    max_k~ : Int32,
    max_mult~ : Int32,
    dir_mult~ : FixedArray[Int32],
  )
  DirMap1(
    base_k~ : Int32,
    min_k~ : Int32,
    max_k~ : Int32,
    live_leaf~ : Int32,
    dir_row~ : FixedArray[Int32],
  )
  DirChain(
    base_k~ : Int32,
    min_k~ : Int32,
    max_k~ : Int32,
    live_leaves~ : FixedArray[Int32],
    dir_head~ : FixedArray[Int32],
    next_eid~ : FixedArray[Int32],
    entry_rows~ : FixedArray[Int32],
  )
}

///|
priv enum HLinearStep {
  LProbePK(
    is_left_join~ : Bool,
    key_leaf~ : Int32,
    key_data~ : FixedArray[Int32],
    key_valid~ : FixedArray[UInt64],
    key_nulls~ : Bool,
    pk_leaf~ : HLeafBound,
    min_key~ : Int32,
    max_key~ : Int32,
    is_dense_id~ : Bool,
    row_of_key~ : FixedArray[Int32],
    right_all_leaves~ : FixedArray[Int32],
  )
  LProbeCSR(
    key_leaf~ : Int32,
    key_base~ : Int32,
    key_data~ : FixedArray[Int32],
    key_valid~ : FixedArray[UInt64],
    key_nulls~ : Bool,
    csr_leaf~ : HLeafBound,
    csr~ : @types.ClusteredCSR,
    mut touched_runs~ : Int32,
  )
  LProbeUnclusteredCSR(
    is_left_join~ : Bool,
    key_leaf~ : Int32,
    key_data~ : FixedArray[Int32],
    key_valid~ : FixedArray[UInt64],
    key_nulls~ : Bool,
    u_leaf~ : HLeafBound,
    ucsr~ : @types.UnclusteredCSR,
    right_all_leaves~ : FixedArray[Int32],
    mut touched_runs~ : Int32,
  )
  LSemiAntiCSR(
    is_anti~ : Bool,
    key_leaf~ : Int32,
    key_data~ : FixedArray[Int32],
    key_valid~ : FixedArray[UInt64],
    key_nulls~ : Bool,
    csr_leaf~ : HLeafBound,
    csr~ : @types.ClusteredCSR,
    col_cmp~ : (FixedArray[Int32], @sql.BinOp, FixedArray[Int32])?,
    mut touched_runs~ : Int32,
  )
  LSemiAntiOffsets(
    is_anti~ : Bool,
    key_leaf~ : Int32,
    key_data~ : FixedArray[Int32],
    key_valid~ : FixedArray[UInt64],
    key_nulls~ : Bool,
    min_key~ : Int32,
    max_key~ : Int32,
    offsets~ : FixedArray[Int32],
    mut touched_runs~ : Int32,
  )
  LSemiAntiUnclusteredCSR(
    is_anti~ : Bool,
    key_leaf~ : Int32,
    key_data~ : FixedArray[Int32],
    key_valid~ : FixedArray[UInt64],
    key_nulls~ : Bool,
    u_leaf~ : HLeafBound,
    ucsr~ : @types.UnclusteredCSR,
    col_cmp~ : (FixedArray[Int32], @sql.BinOp, FixedArray[Int32])?,
    mut touched_runs~ : Int32,
  )
  LSemiAntiBits(
    is_anti~ : Bool,
    key_leaf~ : Int32,
    key_data~ : FixedArray[Int32],
    key_valid~ : FixedArray[UInt64],
    key_nulls~ : Bool,
    base_k~ : Int32,
    min_k~ : Int32,
    max_k~ : Int32,
    has_any~ : Bool,
    kbits~ : FixedArray[UInt64],
  )
  LHashLookup(
    is_left_join~ : Bool,
    key_leaf~ : Int32,
    key_data~ : FixedArray[Int32],
    key_valid~ : FixedArray[UInt64],
    key_nulls~ : Bool,
    lookup~ : HBuiltLookup,
    right_all_leaves~ : FixedArray[Int32],
  )
}

///|
fn bind_pred_ir(
  pir : @plan.HPredIR,
  ct : @types.ColTable,
  tbl : @types.Table,
) -> HBoundPred {
  match pir {
    PAlwaysFalse => BPAlwaysFalse
    PIntConst(base_col~, op~, rhs~, orig~, ..) =>
      match ct.cols[base_col] {
        IntCol(data~, valid~, has_nulls~) =>
          BPIntConst(data~, valid~, has_nulls~, base_col~, op~, rhs~)
        FloatCol(data~, valid~, has_nulls~) =>
          BPFloatConst(
            data~,
            valid~,
            has_nulls~,
            base_col~,
            op~,
            rhs=rhs.to_double(),
          )
        _ => BPFallback(expr=orig)
      }
    PFloatConst(base_col~, op~, rhs~, orig~, ..) =>
      match ct.cols[base_col] {
        FloatCol(data~, valid~, has_nulls~) =>
          BPFloatConst(data~, valid~, has_nulls~, base_col~, op~, rhs~)
        _ => BPFallback(expr=orig)
      }
    PStrEq(base_col~, lit~, orig~, ..) =>
      match ct.cols[base_col] {
        StrCol(dict_ids~, dict_lookup~, valid~, has_nulls~, ..) =>
          match dict_lookup.get(lit) {
            Some(dict_id) =>
              BPStrEq(dict_ids~, valid~, has_nulls~, base_col~, dict_id~)
            None => BPAlwaysFalse
          }
        _ => BPFallback(expr=orig)
      }
    PStrNe(base_col~, lit~, orig~, ..) =>
      match ct.cols[base_col] {
        StrCol(dict_ids~, dict_lookup~, valid~, has_nulls~, ..) =>
          match dict_lookup.get(lit) {
            Some(dict_id) =>
              BPStrNe(dict_ids~, valid~, has_nulls~, base_col~, dict_id~)
            None => BPColIsNotNull(valid~, has_nulls~)
          }
        _ => BPFallback(expr=orig)
      }
    PStrCmp(base_col~, op~, lit~, orig~, ..) =>
      match ct.cols[base_col] {
        StrCol(dict_ids~, dict_vals~, valid~, has_nulls~, ..) => {
          let dlen = dict_vals.length()
          if dlen == 0 {
            return BPAlwaysFalse
          }
          let mut lo = 0
          let mut hi = dlen
          while lo < hi {
            let mid = lo + ((hi - lo) >> 1)
            if dict_vals[mid].lexical_compare(lit) < 0 {
              lo = mid + 1
            } else {
              hi = mid
            }
          }
          let exact = lo < dlen && dict_vals[lo] == lit
          let (is_lt, thr) = match op {
            Lt => (true, lo)
            Le => (true, if exact { lo + 1 } else { lo })
            Gt => (false, if exact { lo + 1 } else { lo })
            Ge => (false, lo)
            _ => return BPFallback(expr=orig)
          }
          if is_lt && thr <= 0 {
            BPAlwaysFalse
          } else if is_lt && thr >= dlen {
            BPColIsNotNull(valid~, has_nulls~)
          } else if !is_lt && thr >= dlen {
            BPAlwaysFalse
          } else if !is_lt && thr <= 0 {
            BPColIsNotNull(valid~, has_nulls~)
          } else {
            BPStrCmp(
              dict_ids~,
              valid~,
              has_nulls~,
              base_col~,
              is_lt~,
              threshold_did=thr,
            )
          }
        }
        _ => BPFallback(expr=orig)
      }
    PIntColCmp(lbase~, op~, rbase~, orig~, ..) =>
      match (ct.cols[lbase], ct.cols[rbase]) {
        (
          IntCol(data=ldata, valid=lvalid, has_nulls=lnulls),
          IntCol(data=rdata, valid=rvalid, has_nulls=rnulls),
        ) =>
          BPIntColCmp(ldata~, lvalid~, lnulls~, rdata~, rvalid~, rnulls~, op~)
        _ => BPFallback(expr=orig)
      }
    PColIsNull(base_col~, ..) =>
      match ct.cols[base_col] {
        IntCol(valid~, has_nulls~, ..)
        | FloatCol(valid~, has_nulls~, ..)
        | BoolCol(valid~, has_nulls~, ..)
        | StrCol(valid~, has_nulls~, ..) => BPColIsNull(valid~, has_nulls~)
      }
    PColIsNotNull(base_col~, ..) =>
      match ct.cols[base_col] {
        IntCol(valid~, has_nulls~, ..)
        | FloatCol(valid~, has_nulls~, ..)
        | BoolCol(valid~, has_nulls~, ..)
        | StrCol(valid~, has_nulls~, ..) => BPColIsNotNull(valid~, has_nulls~)
      }
    PInSet(base_col~, values~, negated~, orig~, ..) =>
      if base_col >= 0 &&
        base_col < ct.cols.length() &&
        base_col < tbl.columns.length() {
        match
          build_in_set_repr_for_col(
            tbl.columns[base_col].col_type,
            ct.cols[base_col],
            values,
          ) {
          Some((set, has_unknown)) =>
            BPInSet(base_col~, has_unknown~, negated~, set~)
          None => BPFallback(expr=orig)
        }
      } else {
        BPFallback(expr=orig)
      }
    PFallback(expr~) => BPFallback(expr~)
  }
}

///|
fn bind_leaf_ir(lir : @plan.HLeafIR, catalog : @types.Catalog) -> HLeafBound? {
  let tbl = match catalog.tables.get(lir.table_name) {
    Some(t) => t
    None =>
      match catalog.get_table(lir.table_name) {
        Some(t) => t
        None => return None
      }
  }
  let ct = tbl.ensure_col_store()
  let (s0, e0) = compute_csr_scan_bounds(tbl, ct, lir.scan_range, true)
  let np = lir.preds.length()
  let preds : Array[HBoundPred] = Array::make(np, BPAlwaysFalse)
  let mut always_false = false
  for i in 0..<np {
    let bp = bind_pred_ir(lir.preds[i], ct, tbl)
    if bp is BPAlwaysFalse {
      always_false = true
    }
    preds[i] = bp
  }
  Some({
    leaf_id: lir.leaf_id,
    tbl,
    ct,
    col_indices: lir.col_indices,
    s0,
    e0,
    preds,
    always_false,
  })
}

///|
fn unpack_int_col_vec(
  cv : @types.ColVec,
) -> (Bool, FixedArray[Int32], FixedArray[UInt64], Bool) {
  match cv {
    IntCol(data~, valid~, has_nulls~) => (true, data, valid, has_nulls)
    _ => (false, [], [], true)
  }
}

///|
fn col_vec_has_nulls(cv : @types.ColVec) -> Bool {
  match cv {
    IntCol(has_nulls~, ..)
    | FloatCol(has_nulls~, ..)
    | BoolCol(has_nulls~, ..)
    | StrCol(has_nulls~, ..) => has_nulls
  }
}

///|
fn check_bound_pred_synopsis(
  bp : HBoundPred,
  synopses : Array[@types.ColSynopsis],
  w : Int32,
) -> Int32 {
  // Returns -1 (skip whole word), 0 (mixed), +1 (all rows match)
  match bp {
    BPAlwaysFalse => -1
    BPIntConst(base_col~, op~, rhs~, ..) =>
      match synopses[base_col] {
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
    BPFloatConst(base_col~, op~, rhs~, ..) =>
      match synopses[base_col] {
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
              } else if mn == mx && mn == rhs {
                1
              } else {
                0
              }
            Ne => if mn == mx && mn == rhs { -1 } else { 0 }
            Lt => if mn >= rhs { -1 } else if mx < rhs { 1 } else { 0 }
            Le => if mn > rhs { -1 } else if mx <= rhs { 1 } else { 0 }
            Gt => if mx <= rhs { -1 } else if mn > rhs { 1 } else { 0 }
            Ge => if mx < rhs { -1 } else if mn >= rhs { 1 } else { 0 }
            _ => 0
          }
        }
        _ => 0
      }
    BPStrEq(base_col~, dict_id~, ..) =>
      match synopses[base_col] {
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
    BPStrNe(base_col~, dict_id~, ..) =>
      match synopses[base_col] {
        StrDictBloom(single_did_w~, ..) =>
          if single_did_w[w] == dict_id {
            -1
          } else {
            0
          }
        _ => 0
      }
    BPStrCmp(base_col~, is_lt~, threshold_did~, ..) =>
      match synopses[base_col] {
        StrDictBloom(single_did_w~, ..) => {
          let sd = single_did_w[w]
          if sd >= 0 {
            let pass = if is_lt {
              sd < threshold_did
            } else {
              sd >= threshold_did
            }
            if pass {
              1
            } else {
              -1
            }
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
fn check_word_kr_bound(
  kr_opt : HKeyRangeFilter?,
  synopses : Array[@types.ColSynopsis],
  w : Int32,
) -> Bool {
  match kr_opt {
    None => true
    Some(kr) =>
      match synopses[kr.base_col] {
        IntZoneMap(min_w~, max_w~, non_empty_w~) =>
          non_empty_w[w] && max_w[w] >= kr.min_k && min_w[w] <= kr.max_k
        _ => true
      }
  }
}

///|
fn get_leaf_key_zonemap(
  leaf : HLeafBound,
  key_base_col : Int32,
) -> (Bool, Int32, Int32) {
  if leaf.always_false || leaf.s0 >= leaf.e0 {
    return (false, 0, -1)
  }
  match leaf.ct.synopses[key_base_col] {
    IntZoneMap(min_w~, max_w~, non_empty_w~) => {
      let w0 = leaf.s0 >> 6
      let w1 = (leaf.e0 - 1) >> 6
      let mut zmin = 0x7fffffff
      let mut zmax = -0x7fffffff - 1
      let mut any = false
      for w in w0..<=w1 {
        if non_empty_w[w] {
          if min_w[w] < zmin {
            zmin = min_w[w]
          }
          if max_w[w] > zmax {
            zmax = max_w[w]
          }
          any = true
        }
      }
      (any, zmin, zmax)
    }
    _ => (false, 0, -1)
  }
}

///|
fn eval_bound_preds_row(
  leaf : HLeafBound,
  r : Int32,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Bool raise @types.SqlOptError {
  for bp in leaf.preds {
    match bp {
      BPAlwaysFalse => return false
      BPIntConst(data~, valid~, has_nulls~, op~, rhs~, ..) =>
        if (has_nulls && !@types.bitmap_is_valid(valid, r)) ||
          !eval_int_cmp(op, data[r], rhs) {
          return false
        }
      BPFloatConst(data~, valid~, has_nulls~, op~, rhs~, ..) =>
        if (has_nulls && !@types.bitmap_is_valid(valid, r)) ||
          !eval_float_cmp(op, data[r], rhs) {
          return false
        }
      BPStrEq(dict_ids~, valid~, has_nulls~, dict_id~, ..) =>
        if (has_nulls && !@types.bitmap_is_valid(valid, r)) ||
          dict_ids[r] != dict_id {
          return false
        }
      BPStrNe(dict_ids~, valid~, has_nulls~, dict_id~, ..) =>
        if (has_nulls && !@types.bitmap_is_valid(valid, r)) ||
          dict_ids[r] == dict_id {
          return false
        }
      BPStrCmp(dict_ids~, valid~, has_nulls~, is_lt~, threshold_did~, ..) =>
        if (has_nulls && !@types.bitmap_is_valid(valid, r)) ||
          (if is_lt {
            dict_ids[r] >= threshold_did
          } else {
            dict_ids[r] < threshold_did
          }) {
          return false
        }
      BPIntColCmp(ldata~, lvalid~, lnulls~, rdata~, rvalid~, rnulls~, op~) =>
        if (lnulls && !@types.bitmap_is_valid(lvalid, r)) ||
          (rnulls && !@types.bitmap_is_valid(rvalid, r)) ||
          !eval_int_cmp(op, ldata[r], rdata[r]) {
          return false
        }
      BPColIsNull(valid~, has_nulls~) =>
        if !has_nulls || @types.bitmap_is_valid(valid, r) {
          return false
        }
      BPColIsNotNull(valid~, has_nulls~) =>
        if has_nulls && !@types.bitmap_is_valid(valid, r) {
          return false
        }
      BPInSet(base_col~, has_unknown~, negated~, set~) =>
        if !in_set_pass_row(
            set,
            has_unknown,
            negated,
            leaf.ct.cols[base_col],
            r,
          ) {
          return false
        }
      BPFallback(expr~) => {
        let empty_env : Map[@plan.ColId, @types.Value] = Map([])
        let ncols = leaf.col_indices.length()
        let src_r = leaf.tbl.rows[r]
        let prow = Array::make(ncols, @types.Value::Null)
        for k in 0..<ncols {
          prow[k] = src_r[leaf.col_indices[k]]
        }
        if !eval_predicate(expr, prow, empty_env, catalog, stats) {
          return false
        }
      }
    }
  }
  true
}

///|
fn tighten_bounds_by_kr(
  leaf : HLeafBound,
  kr_opt : HKeyRangeFilter?,
) -> (Int32, Int32) {
  let mut s0 = leaf.s0
  let mut e0 = leaf.e0
  match (kr_opt, leaf.ct.csr) {
    (Some(kr), Some(csr)) if csr.col_idx == kr.base_col => {
      if kr.max_k < csr.min_key || kr.min_k > csr.max_key {
        return (0, 0)
      }
      let lo_d = if kr.min_k <= csr.min_key {
        0
      } else {
        kr.min_k - csr.min_key
      }
      let hi_d = if kr.max_k >= csr.max_key {
        csr.max_key - csr.min_key + 1
      } else {
        kr.max_k - csr.min_key + 1
      }
      if csr.offsets[lo_d] > s0 {
        s0 = csr.offsets[lo_d]
      }
      if csr.offsets[hi_d] < e0 {
        e0 = csr.offsets[hi_d]
      }
    }
    _ => ()
  }
  if s0 >= e0 {
    return (0, 0)
  }
  (s0, e0)
}

///|
fn fill_blk_sel(
  leaf : HLeafBound,
  kr_opt : HKeyRangeFilter?,
  base : Int32,
  s0 : Int32,
  e0 : Int32,
  blk_sel : FixedArray[Int32],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Int32 raise @types.SqlOptError {
  let w = base >> 6
  let syns = leaf.ct.synopses
  if !check_word_kr_bound(kr_opt, syns, w) {
    return 0
  }
  let nfp = leaf.preds.length()
  let b_lo = if s0 > base { s0 } else { base }
  let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
  if nfp == 0 {
    stats.rows_scanned += 1
    stats.logical_rows_scanned += b_hi - b_lo
    let mut cnt = 0
    for r in b_lo..<b_hi {
      blk_sel[cnt] = r
      cnt += 1
    }
    return cnt
  }
  if nfp == 1 {
    let bp0 = leaf.preds[0]
    let z = check_bound_pred_synopsis(bp0, syns, w)
    if z < 0 {
      return 0
    }
    stats.rows_scanned += 1
    stats.logical_rows_scanned += b_hi - b_lo
    let mut cnt = 0
    match bp0 {
      BPStrEq(dict_ids~, valid~, has_nulls~, dict_id~, ..) => {
        if z > 0 && !has_nulls {
          for r in b_lo..<b_hi {
            blk_sel[cnt] = r
            cnt += 1
          }
        } else if !has_nulls {
          for r in b_lo..<b_hi {
            if dict_ids[r] == dict_id {
              blk_sel[cnt] = r
              cnt += 1
            }
          }
        } else {
          for r in b_lo..<b_hi {
            if @types.bitmap_is_valid(valid, r) && dict_ids[r] == dict_id {
              blk_sel[cnt] = r
              cnt += 1
            }
          }
        }
        return cnt
      }
      BPStrCmp(dict_ids~, valid~, has_nulls~, is_lt~, threshold_did~, ..) => {
        if z > 0 && !has_nulls {
          for r in b_lo..<b_hi {
            blk_sel[cnt] = r
            cnt += 1
          }
        } else if !has_nulls {
          if is_lt {
            for r in b_lo..<b_hi {
              if dict_ids[r] < threshold_did {
                blk_sel[cnt] = r
                cnt += 1
              }
            }
          } else {
            for r in b_lo..<b_hi {
              if dict_ids[r] >= threshold_did {
                blk_sel[cnt] = r
                cnt += 1
              }
            }
          }
        } else if is_lt {
          for r in b_lo..<b_hi {
            if @types.bitmap_is_valid(valid, r) && dict_ids[r] < threshold_did {
              blk_sel[cnt] = r
              cnt += 1
            }
          }
        } else {
          for r in b_lo..<b_hi {
            if @types.bitmap_is_valid(valid, r) && dict_ids[r] >= threshold_did {
              blk_sel[cnt] = r
              cnt += 1
            }
          }
        }
        return cnt
      }
      BPIntConst(data~, valid~, has_nulls~, op~, rhs~, ..) => {
        if z > 0 && !has_nulls {
          for r in b_lo..<b_hi {
            blk_sel[cnt] = r
            cnt += 1
          }
        } else if !has_nulls {
          for r in b_lo..<b_hi {
            if eval_int_cmp(op, data[r], rhs) {
              blk_sel[cnt] = r
              cnt += 1
            }
          }
        } else {
          for r in b_lo..<b_hi {
            if @types.bitmap_is_valid(valid, r) &&
              eval_int_cmp(op, data[r], rhs) {
              blk_sel[cnt] = r
              cnt += 1
            }
          }
        }
        return cnt
      }
      BPFloatConst(data~, valid~, has_nulls~, op~, rhs~, ..) => {
        if z > 0 && !has_nulls {
          for r in b_lo..<b_hi {
            blk_sel[cnt] = r
            cnt += 1
          }
        } else if !has_nulls {
          for r in b_lo..<b_hi {
            if eval_float_cmp(op, data[r], rhs) {
              blk_sel[cnt] = r
              cnt += 1
            }
          }
        } else {
          for r in b_lo..<b_hi {
            if @types.bitmap_is_valid(valid, r) &&
              eval_float_cmp(op, data[r], rhs) {
              blk_sel[cnt] = r
              cnt += 1
            }
          }
        }
        return cnt
      }
      BPInSet(base_col~, has_unknown~, negated~, set~) => {
        let cv = leaf.ct.cols[base_col]
        for r in b_lo..<b_hi {
          if in_set_pass_row(set, has_unknown, negated, cv, r) {
            blk_sel[cnt] = r
            cnt += 1
          }
        }
        return cnt
      }
      _ => ()
    }
  } else if nfp == 2 {
    let bp0 = leaf.preds[0]
    let z0 = check_bound_pred_synopsis(bp0, syns, w)
    if z0 < 0 {
      return 0
    }
    let bp1 = leaf.preds[1]
    let z1 = check_bound_pred_synopsis(bp1, syns, w)
    if z1 < 0 {
      return 0
    }
    stats.rows_scanned += 1
    stats.logical_rows_scanned += b_hi - b_lo
    let mut cnt = 0
    match (bp0, bp1) {
      (
        BPIntConst(data=d1, has_nulls=false, base_col=bc1, op=op1, rhs=r1, ..),
        BPIntConst(has_nulls=false, base_col=bc2, op=op2, rhs=r2, ..),
      ) if bc1 == bc2 => {
        if z0 > 0 && z1 > 0 {
          for r in b_lo..<b_hi {
            blk_sel[cnt] = r
            cnt += 1
          }
        } else {
          for r in b_lo..<b_hi {
            let v = d1[r]
            if eval_int_cmp(op1, v, r1) && eval_int_cmp(op2, v, r2) {
              blk_sel[cnt] = r
              cnt += 1
            }
          }
        }
        return cnt
      }
      _ => ()
    }
  } else {
    for bp in leaf.preds {
      if check_bound_pred_synopsis(bp, syns, w) < 0 {
        return 0
      }
    }
    stats.rows_scanned += 1
    stats.logical_rows_scanned += b_hi - b_lo
  }
  let mut cnt = 0
  for r in b_lo..<b_hi {
    if eval_bound_preds_row(leaf, r, catalog, stats) {
      blk_sel[cnt] = r
      cnt += 1
    }
  }
  cnt
}

///|
fn step_is_commutable_1to1(st : HLinearStep) -> Int32 {
  // Returns key_leaf if strict 1-to-1 inner filter/map/bitset safe to hoist over LProbeCSR/LProbeUnclusteredCSR; else -1.
  match st {
    LProbePK(is_left_join=false, key_leaf~, ..) => key_leaf
    LSemiAntiBits(key_leaf~, ..) | LSemiAntiOffsets(key_leaf~, ..) => key_leaf
    LHashLookup(is_left_join=false, key_leaf~, lookup~, ..) =>
      match lookup {
        DirMap1(..) | EmptyLookup => key_leaf
        DirFilter(max_mult~, ..) => if max_mult <= 1 { key_leaf } else { -1 }
        DirChain(..) => -1
      }
    _ => -1
  }
}

///|
fn step_defines_leaf(st : HLinearStep) -> Int32 {
  match st {
    LProbePK(pk_leaf~, ..) => pk_leaf.leaf_id
    LProbeCSR(csr_leaf~, ..) => csr_leaf.leaf_id
    LProbeUnclusteredCSR(u_leaf~, ..) => u_leaf.leaf_id
    LHashLookup(lookup=DirMap1(live_leaf~, ..), ..) => live_leaf
    _ => -1
  }
}

///|
fn pk_step_has_filter(st : HLinearStep) -> Bool {
  match st {
    LProbePK(is_left_join=false, pk_leaf~, ..) =>
      !pk_leaf.preds.is_empty() ||
      pk_leaf.s0 > 0 ||
      pk_leaf.e0 < pk_leaf.ct.nrows
    _ => false
  }
}

///|
fn hoist_1to1_before_csr(steps : Array[HLinearStep]) -> Unit {
  let n = steps.length()
  if n < 2 {
    return
  }
  // Pass 1: hoist strict 1-to-1 inner steps ahead of LProbeCSR / inner LProbeUnclusteredCSR when independent.
  for i in 1..<n {
    let mut j = i
    while j > 0 {
      let kl = step_is_commutable_1to1(steps[j])
      if kl < 0 {
        break
      }
      match steps[j - 1] {
        LProbeCSR(csr_leaf~, ..) if kl != csr_leaf.leaf_id => {
          let tmp = steps[j - 1]
          steps[j - 1] = steps[j]
          steps[j] = tmp
          j -= 1
        }
        LProbeUnclusteredCSR(is_left_join=false, u_leaf~, ..) if kl !=
          u_leaf.leaf_id => {
          let tmp = steps[j - 1]
          steps[j - 1] = steps[j]
          steps[j] = tmp
          j -= 1
        }
        _ => break
      }
    }
  }
  // Pass 2: reorder selective/filtered inner LProbePK ahead of unfiltered LProbePK when dependency-safe.
  for i in 1..<n {
    if !pk_step_has_filter(steps[i]) {
      continue
    }
    let mut j = i
    while j > 0 {
      let kl = step_is_commutable_1to1(steps[j])
      let def_prev = step_defines_leaf(steps[j - 1])
      if kl >= 0 &&
        kl != def_prev &&
        steps[j - 1] is LProbePK(is_left_join=false, ..) &&
        !pk_step_has_filter(steps[j - 1]) {
        let tmp = steps[j - 1]
        steps[j - 1] = steps[j]
        steps[j] = tmp
        j -= 1
      } else {
        break
      }
    }
  }
}

///|
fn HLinearStep::is_strict_1to1(self : HLinearStep) -> Bool {
  match self {
    LProbePK(is_left_join~, ..) => !is_left_join
    LProbeCSR(..) | LProbeUnclusteredCSR(..) => false
    LSemiAntiCSR(..)
    | LSemiAntiOffsets(..)
    | LSemiAntiUnclusteredCSR(..)
    | LSemiAntiBits(..) => true
    LHashLookup(is_left_join~, lookup~, ..) =>
      if is_left_join {
        false
      } else {
        match lookup {
          DirMap1(..) | EmptyLookup => true
          DirFilter(max_mult~, ..) => max_mult <= 1
          DirChain(..) => false
        }
      }
  }
}

///|
fn eval_1to1_step(
  step : HLinearStep,
  cur_rows : FixedArray[Int32],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Bool raise @types.SqlOptError {
  match step {
    LProbePK(
      key_leaf~,
      key_data~,
      key_valid~,
      key_nulls~,
      pk_leaf~,
      min_key~,
      max_key~,
      is_dense_id~,
      row_of_key~,
      ..
    ) => {
      let r = cur_rows[key_leaf]
      if r < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, r)) {
        return false
      }
      let kv = key_data[r]
      if kv < min_key || kv > max_key {
        return false
      }
      let pk_nrows = pk_leaf.ct.nrows
      let pr = if is_dense_id {
        @verified.dense_pk_row_index_safe(kv, min_key, pk_nrows)
      } else {
        row_of_key[@verified.direct_hash_offset_safe(kv, min_key, max_key)]
      }
      if !@verified.pk_scan_window_contains(
          pr,
          pk_leaf.s0,
          pk_leaf.e0,
          pk_nrows,
        ) {
        return false
      }
      if !pk_leaf.preds.is_empty() &&
        !eval_bound_preds_row(pk_leaf, pr, catalog, stats) {
        return false
      }
      cur_rows[pk_leaf.leaf_id] = pr
      true
    }
    LSemiAntiBits(
      is_anti~,
      key_leaf~,
      key_data~,
      key_valid~,
      key_nulls~,
      base_k~,
      min_k~,
      max_k~,
      has_any~,
      kbits~,
    ) => {
      if !has_any {
        return is_anti
      }
      let r = cur_rows[key_leaf]
      if r < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, r)) {
        return is_anti
      }
      let kv = key_data[r]
      let matched = if kv >= min_k && kv <= max_k {
        let d = kv - base_k
        if kbits.length() == 1 {
          ((kbits[0] >> (d & 63)) & 1UL) != 0UL
        } else {
          ((kbits[d >> 6] >> (d & 63)) & 1UL) != 0UL
        }
      } else {
        false
      }
      matched != is_anti
    }
    LSemiAntiOffsets(
      is_anti~,
      key_leaf~,
      key_data~,
      key_valid~,
      key_nulls~,
      min_key~,
      max_key~,
      offsets~,
      ..
    ) as so => {
      let r = cur_rows[key_leaf]
      if r < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, r)) {
        return is_anti
      }
      let kv = key_data[r]
      let matched = if kv >= min_key && kv <= max_key {
        let kd = kv - min_key
        so.touched_runs += 1
        offsets[kd + 1] > offsets[kd]
      } else {
        false
      }
      matched != is_anti
    }
    LSemiAntiUnclusteredCSR(
      is_anti~,
      key_leaf~,
      key_data~,
      key_valid~,
      key_nulls~,
      u_leaf~,
      ucsr~,
      col_cmp~,
      ..
    ) as su => {
      let r = cur_rows[key_leaf]
      if r < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, r)) {
        return is_anti
      }
      let kv = key_data[r]
      let mut matched = false
      if !u_leaf.always_false &&
        u_leaf.s0 < u_leaf.e0 &&
        kv >= ucsr.min_key &&
        kv <= ucsr.max_key {
        let kd = kv - ucsr.min_key
        let p_lo = ucsr.offsets[kd]
        let p_hi = ucsr.offsets[kd + 1]
        if p_lo < p_hi {
          su.touched_runs += 1
          let rids = ucsr.row_ids
          let s0 = u_leaf.s0
          let e0 = u_leaf.e0
          if u_leaf.preds.is_empty() {
            for pi in p_lo..<p_hi {
              let rr = rids[pi]
              if rr >= s0 && rr < e0 {
                matched = true
                break
              }
            }
          } else {
            match col_cmp {
              Some((dl, cop, dr)) =>
                for pi in p_lo..<p_hi {
                  let rr = rids[pi]
                  if rr >= s0 && rr < e0 && eval_int_cmp(cop, dl[rr], dr[rr]) {
                    matched = true
                    break
                  }
                }
              None =>
                for pi in p_lo..<p_hi {
                  let rr = rids[pi]
                  if rr >= s0 &&
                    rr < e0 &&
                    eval_bound_preds_row(u_leaf, rr, catalog, stats) {
                    matched = true
                    break
                  }
                }
            }
          }
        }
      }
      matched != is_anti
    }
    LSemiAntiCSR(
      is_anti~,
      key_leaf~,
      key_data~,
      key_valid~,
      key_nulls~,
      csr_leaf~,
      csr~,
      col_cmp~,
      ..
    ) as sa => {
      let r = cur_rows[key_leaf]
      if r < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, r)) {
        return is_anti
      }
      let kv = key_data[r]
      let mut matched = false
      if !csr_leaf.always_false &&
        csr_leaf.s0 < csr_leaf.e0 &&
        kv >= csr.min_key &&
        kv <= csr.max_key {
        let kd = kv - csr.min_key
        let mut r_lo = csr.offsets[kd]
        let mut r_hi = csr.offsets[kd + 1]
        if r_lo < csr_leaf.s0 {
          r_lo = csr_leaf.s0
        }
        if r_hi > csr_leaf.e0 {
          r_hi = csr_leaf.e0
        }
        if r_lo <= r_hi &&
          @verified.csr_run_slice_len(r_lo, r_hi, csr_leaf.ct.nrows) > 0 {
          sa.touched_runs += 1
          if csr_leaf.preds.is_empty() {
            matched = true
          } else {
            match col_cmp {
              Some((dl, cop, dr)) =>
                for cr_idx in r_lo..<r_hi {
                  if eval_int_cmp(cop, dl[cr_idx], dr[cr_idx]) {
                    matched = true
                    break
                  }
                }
              None =>
                for cr_idx in r_lo..<r_hi {
                  if eval_bound_preds_row(csr_leaf, cr_idx, catalog, stats) {
                    matched = true
                    break
                  }
                }
            }
          }
        }
      }
      matched != is_anti
    }
    LHashLookup(key_leaf~, key_data~, key_valid~, key_nulls~, lookup~, ..) => {
      let r = cur_rows[key_leaf]
      if r < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, r)) {
        return false
      }
      let kv = key_data[r]
      match lookup {
        EmptyLookup => false
        DirFilter(base_k~, min_k~, max_k~, dir_mult~, ..) =>
          kv >= min_k && kv <= max_k && dir_mult[kv - base_k] > 0
        DirMap1(base_k~, min_k~, max_k~, live_leaf~, dir_row~) =>
          if kv >= min_k && kv <= max_k {
            let br = dir_row[kv - base_k]
            if br >= 0 {
              cur_rows[live_leaf] = br
              true
            } else {
              false
            }
          } else {
            false
          }
        DirChain(..) => false
      }
    }
    LProbeCSR(..) | LProbeUnclusteredCSR(..) => false
  }
}

///|
fn flush_linear_csr_stats(
  steps : Array[HLinearStep],
  stats : @types.ExecStats,
) -> Unit {
  for st in steps {
    match st {
      LProbeCSR(touched_runs~, ..) as cn =>
        if touched_runs > 0 {
          stats.rows_scanned += @types.valid_word_count(touched_runs)
          stats.logical_rows_scanned += touched_runs
          cn.touched_runs = 0
        }
      LProbeUnclusteredCSR(touched_runs~, ..) as un =>
        if touched_runs > 0 {
          stats.rows_scanned += @types.valid_word_count(touched_runs)
          stats.logical_rows_scanned += touched_runs
          un.touched_runs = 0
        }
      LSemiAntiCSR(touched_runs~, ..) as sa =>
        if touched_runs > 0 {
          stats.rows_scanned += @types.valid_word_count(touched_runs)
          stats.logical_rows_scanned += touched_runs
          sa.touched_runs = 0
        }
      LSemiAntiOffsets(touched_runs~, ..) as so =>
        if touched_runs > 0 {
          stats.rows_scanned += @types.valid_word_count(touched_runs)
          stats.logical_rows_scanned += touched_runs
          so.touched_runs = 0
        }
      LSemiAntiUnclusteredCSR(touched_runs~, ..) as su =>
        if touched_runs > 0 {
          stats.rows_scanned += @types.valid_word_count(touched_runs)
          stats.logical_rows_scanned += touched_runs
          su.touched_runs = 0
        }
      _ => ()
    }
  }
}

///|
priv enum HNumExpr {
  HConst(val~ : Double, is_int~ : Bool)
  HIntCol(
    leaf_id~ : Int32,
    leaf_null~ : Bool,
    data~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
  )
  HFloatCol(
    leaf_id~ : Int32,
    leaf_null~ : Bool,
    data~ : FixedArray[Double],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
  )
  HCoalesce(inner~ : HNumExpr, default_val~ : Double, is_int~ : Bool)
  HStrDictEqCase(
    leaf_id~ : Int32,
    leaf_null~ : Bool,
    dict_ids~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    target_did~ : Int32,
    then_val~ : Double,
    else_val~ : Double,
    is_int~ : Bool,
  )
  HIntEqCase(
    leaf_id~ : Int32,
    leaf_null~ : Bool,
    data~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    target_val~ : Int32,
    then_val~ : Double,
    else_val~ : Double,
    is_int~ : Bool,
  )
  HBoolEqCase(
    leaf_id~ : Int32,
    leaf_null~ : Bool,
    data~ : FixedArray[Bool],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    target_val~ : Bool,
    then_val~ : Double,
    else_val~ : Double,
    is_int~ : Bool,
  )
  HNeg(inner~ : HNumExpr, is_int~ : Bool)
  HBin(op~ : @sql.BinOp, l~ : HNumExpr, r~ : HNumExpr, is_int~ : Bool)
}

///|
fn HNumExpr::is_int_type(self : HNumExpr) -> Bool {
  match self {
    HConst(is_int~, ..)
    | HCoalesce(is_int~, ..)
    | HStrDictEqCase(is_int~, ..)
    | HIntEqCase(is_int~, ..)
    | HBoolEqCase(is_int~, ..)
    | HNeg(is_int~, ..)
    | HBin(is_int~, ..) => is_int
    HIntCol(..) => true
    HFloatCol(..) => false
  }
}

///|
fn HNumExpr::can_be_null(self : HNumExpr) -> Bool {
  match self {
    HConst(..)
    | HCoalesce(..)
    | HStrDictEqCase(..)
    | HIntEqCase(..)
    | HBoolEqCase(..) => false
    HIntCol(leaf_null~, has_nulls~, ..)
    | HFloatCol(leaf_null~, has_nulls~, ..) => leaf_null || has_nulls
    HNeg(inner~, ..) => inner.can_be_null()
    HBin(l~, r~, ..) => l.can_be_null() || r.can_be_null()
  }
}

///|
fn bind_hnum_ir(ir : @plan.HNumIR, leaves : Array[HLeafBound]) -> HNumExpr? {
  match ir {
    HNConst(val~, is_int~) => Some(HConst(val~, is_int~))
    HNCol(leaf_id~, base_col~, leaf_null~) =>
      match leaves[leaf_id].ct.cols[base_col] {
        IntCol(data~, valid~, has_nulls~) =>
          Some(HIntCol(leaf_id~, leaf_null~, data~, valid~, has_nulls~))
        FloatCol(data~, valid~, has_nulls~) =>
          Some(HFloatCol(leaf_id~, leaf_null~, data~, valid~, has_nulls~))
        _ => None
      }
    HNCoalesce(inner~, default_val~) =>
      match (bind_hnum_ir(inner, leaves), default_val) {
        (Some(fi), Int(di)) =>
          Some(
            HCoalesce(
              inner=fi,
              default_val=di.to_double(),
              is_int=fi.is_int_type(),
            ),
          )
        (Some(fi), Float(df)) =>
          Some(HCoalesce(inner=fi, default_val=df, is_int=false))
        _ => None
      }
    HNSegEqCase(
      leaf_id~,
      base_col~,
      leaf_null~,
      lit~,
      then_val~,
      else_val~,
      is_int~,
    ) =>
      match (leaves[leaf_id].ct.cols[base_col], lit) {
        (StrCol(dict_ids~, dict_lookup~, valid~, has_nulls~, ..), Str(target)) => {
          let target_did = match dict_lookup.get(target) {
            Some(id) => id
            None => -999
          }
          Some(
            HStrDictEqCase(
              leaf_id~,
              leaf_null~,
              dict_ids~,
              valid~,
              has_nulls~,
              target_did~,
              then_val~,
              else_val~,
              is_int~,
            ),
          )
        }
        (IntCol(data~, valid~, has_nulls~), Int(target_val)) =>
          Some(
            HIntEqCase(
              leaf_id~,
              leaf_null~,
              data~,
              valid~,
              has_nulls~,
              target_val~,
              then_val~,
              else_val~,
              is_int~,
            ),
          )
        (BoolCol(data~, valid~, has_nulls~), Bool(target_val)) =>
          Some(
            HBoolEqCase(
              leaf_id~,
              leaf_null~,
              data~,
              valid~,
              has_nulls~,
              target_val~,
              then_val~,
              else_val~,
              is_int~,
            ),
          )
        _ => None
      }
    HNNeg(inner~) =>
      match bind_hnum_ir(inner, leaves) {
        Some(f) => Some(HNeg(inner=f, is_int=f.is_int_type()))
        None => None
      }
    HNBin(op~, l~, r~) =>
      match (bind_hnum_ir(l, leaves), bind_hnum_ir(r, leaves)) {
        (Some(fl), Some(fr)) =>
          Some(
            HBin(
              op~,
              l=fl,
              r=fr,
              is_int=op != Div && fl.is_int_type() && fr.is_int_type(),
            ),
          )
        _ => None
      }
  }
}

///|
fn eval_hnum_nonnull(fe : HNumExpr, cur_rows : FixedArray[Int32]) -> Double {
  match fe {
    HConst(val~, ..) => val
    HIntCol(leaf_id~, data~, ..) => data[cur_rows[leaf_id]].to_double()
    HFloatCol(leaf_id~, data~, ..) => data[cur_rows[leaf_id]]
    HCoalesce(inner~, default_val~, ..) => {
      let (v, ok) = eval_hnum_checked(inner, cur_rows)
      if ok {
        v
      } else {
        default_val
      }
    }
    HStrDictEqCase(
      leaf_id~,
      leaf_null~,
      dict_ids~,
      valid~,
      has_nulls~,
      target_did~,
      then_val~,
      else_val~,
      ..
    ) => {
      let r = cur_rows[leaf_id]
      if target_did >= 0 &&
        (!leaf_null || r >= 0) &&
        (!has_nulls || @types.bitmap_is_valid(valid, r)) &&
        dict_ids[r] == target_did {
        then_val
      } else {
        else_val
      }
    }
    HIntEqCase(
      leaf_id~,
      leaf_null~,
      data~,
      valid~,
      has_nulls~,
      target_val~,
      then_val~,
      else_val~,
      ..
    ) => {
      let r = cur_rows[leaf_id]
      if (!leaf_null || r >= 0) &&
        (!has_nulls || @types.bitmap_is_valid(valid, r)) &&
        data[r] == target_val {
        then_val
      } else {
        else_val
      }
    }
    HBoolEqCase(
      leaf_id~,
      leaf_null~,
      data~,
      valid~,
      has_nulls~,
      target_val~,
      then_val~,
      else_val~,
      ..
    ) => {
      let r = cur_rows[leaf_id]
      if (!leaf_null || r >= 0) &&
        (!has_nulls || @types.bitmap_is_valid(valid, r)) &&
        data[r] == target_val {
        then_val
      } else {
        else_val
      }
    }
    HNeg(inner~, ..) => -eval_hnum_nonnull(inner, cur_rows)
    HBin(op~, l~, r~, ..) => {
      let lv = eval_hnum_nonnull(l, cur_rows)
      let rv = eval_hnum_nonnull(r, cur_rows)
      match op {
        Add => lv + rv
        Sub => lv - rv
        Div => lv / rv
        _ => lv * rv
      }
    }
  }
}

///|
fn eval_hnum_checked(
  fe : HNumExpr,
  cur_rows : FixedArray[Int32],
) -> (Double, Bool) {
  match fe {
    HConst(val~, ..) => (val, true)
    HIntCol(leaf_id~, leaf_null~, data~, valid~, has_nulls~) => {
      let r = cur_rows[leaf_id]
      if (leaf_null && r < 0) ||
        (has_nulls && !@types.bitmap_is_valid(valid, r)) {
        (0.0, false)
      } else {
        (data[r].to_double(), true)
      }
    }
    HFloatCol(leaf_id~, leaf_null~, data~, valid~, has_nulls~) => {
      let r = cur_rows[leaf_id]
      if (leaf_null && r < 0) ||
        (has_nulls && !@types.bitmap_is_valid(valid, r)) {
        (0.0, false)
      } else {
        (data[r], true)
      }
    }
    HCoalesce(inner~, default_val~, ..) => {
      let (v, ok) = eval_hnum_checked(inner, cur_rows)
      if ok {
        (v, true)
      } else {
        (default_val, true)
      }
    }
    HStrDictEqCase(..) | HIntEqCase(..) | HBoolEqCase(..) =>
      (eval_hnum_nonnull(fe, cur_rows), true)
    HNeg(inner~, ..) => {
      let (v, ok) = eval_hnum_checked(inner, cur_rows)
      (-v, ok)
    }
    HBin(op~, l~, r~, ..) => {
      let (lv, lok) = eval_hnum_checked(l, cur_rows)
      if !lok {
        return (0.0, false)
      }
      let (rv, rok) = eval_hnum_checked(r, cur_rows)
      if !rok {
        return (0.0, false)
      }
      let res = match op {
        Add => lv + rv
        Sub => lv - rv
        Div => lv / rv
        _ => lv * rv
      }
      (res, true)
    }
  }
}

///|
priv enum HAggKind {
  HACountStar
  HACountCol(leaf_id~ : Int32, col_vec~ : @types.ColVec, leaf_null~ : Bool)
  HASum(fe~ : HNumExpr, nonnull~ : Bool, is_int~ : Bool)
  HAAvg(fe~ : HNumExpr, nonnull~ : Bool)
  HAMinInt(
    leaf_id~ : Int32,
    leaf_null~ : Bool,
    data~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
  )
  HAMaxInt(
    leaf_id~ : Int32,
    leaf_null~ : Bool,
    data~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
  )
  HAMinFloat(
    leaf_id~ : Int32,
    leaf_null~ : Bool,
    data~ : FixedArray[Double],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
  )
  HAMaxFloat(
    leaf_id~ : Int32,
    leaf_null~ : Bool,
    data~ : FixedArray[Double],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
  )
  HAMinStr(
    leaf_id~ : Int32,
    dict_ids~ : FixedArray[Int32],
    dict_vals~ : Array[String],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    leaf_null~ : Bool,
  )
  HAMaxStr(
    leaf_id~ : Int32,
    dict_ids~ : FixedArray[Int32],
    dict_vals~ : Array[String],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    leaf_null~ : Bool,
  )
}

///|
priv enum HGroupMode {
  GScalar
  GUniqueDirect1(
    d_lid~ : Int32,
    leaf_id~ : Int32,
    data~ : FixedArray[Int32],
    mut last_d_row~ : Int32,
    mut last_gid~ : Int32,
    g_keys~ : Array[Int32],
  )
  GUniqueDirect2(
    d_lid~ : Int32,
    leaf0~ : Int32,
    d0~ : FixedArray[Int32],
    leaf1~ : Int32,
    d1~ : FixedArray[Int32],
    mut last_d_row~ : Int32,
    mut last_gid~ : Int32,
    g_k0~ : Array[Int32],
    g_k1~ : Array[Int32],
  )
  GStrDictDirect(
    leaf_id~ : Int32,
    dict_ids~ : FixedArray[Int32],
    dict_vals~ : Array[String],
    nd~ : Int32,
    needs_seen~ : Bool,
    seen~ : FixedArray[Bool],
  )
  GStrDict1(
    leaf_id~ : Int32,
    leaf_null~ : Bool,
    dict_ids~ : FixedArray[Int32],
    dict_vals~ : Array[String],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    did_to_gid~ : FixedArray[Int32],
    mut null_gid~ : Int32,
    g_dids~ : Array[Int32],
  )
  GStreamInt1(
    leaf_id~ : Int32,
    leaf_null~ : Bool,
    data~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    max_groups~ : Int32,
    mut has_last~ : Bool,
    mut last_isnull~ : Bool,
    mut last_k~ : Int32,
    mut last_gid~ : Int32,
    g_keys~ : Array[Int32],
    g_nulls~ : Array[Bool],
  )
  GHashInt1(
    leaf_id~ : Int32,
    leaf_null~ : Bool,
    data~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
    mut ht_cap~ : Int32,
    mut ht_keys~ : FixedArray[Int32],
    mut ht_gids~ : FixedArray[Int32],
    mut null_gid~ : Int32,
    mut has_last~ : Bool,
    mut last_k~ : Int32,
    mut last_gid~ : Int32,
    g_keys~ : Array[Int32],
    g_nulls~ : Array[Bool],
  )
  GHashInt2(
    leaf0~ : Int32,
    d0~ : FixedArray[Int32],
    leaf1~ : Int32,
    d1~ : FixedArray[Int32],
    mut ht_cap~ : Int32,
    mut ht_keys~ : FixedArray[UInt64],
    mut ht_gids~ : FixedArray[Int32],
    mut has_last~ : Bool,
    mut last_u~ : UInt64,
    mut last_gid~ : Int32,
    g_k0~ : Array[Int32],
    g_k1~ : Array[Int32],
  )
  GHash2(
    leaf0~ : Int32,
    cv0~ : @types.ColVec,
    lnull0~ : Bool,
    leaf1~ : Int32,
    cv1~ : @types.ColVec,
    lnull1~ : Bool,
    mut ht_cap~ : Int32,
    mut ht_keys~ : FixedArray[UInt64],
    mut ht_gids~ : FixedArray[Int32],
    g_v0~ : Array[@types.Value],
    g_v1~ : Array[@types.Value],
  )
}

///|
priv struct HolisticAggSink {
  gmode : HGroupMode
  aggs : Array[HAggKind]
  mut num_g : Int32
  mut cap : Int32
  mut stopped : Bool
  mut rows_pushed : Int32
  mut cnt0 : FixedArray[Int32]
  mut sum0 : FixedArray[Double]
  mut cnt1 : FixedArray[Int32]
  mut sum1 : FixedArray[Double]
  cnts : Array[FixedArray[Int32]]
  sums : Array[FixedArray[Double]]
  ints : Array[FixedArray[Int32]]
}

///|
fn agg_needs_sum(ak : HAggKind) -> Bool {
  match ak {
    HASum(..) | HAAvg(..) | HAMinFloat(..) | HAMaxFloat(..) => true
    _ => false
  }
}

///|
fn HolisticAggSink::new(
  gmode : HGroupMode,
  aggs : Array[HAggKind],
  init_cap : Int32,
) -> HolisticAggSink {
  let m = aggs.length()
  let cap = match gmode {
    GStrDictDirect(nd~, ..) => nd
    _ => if init_cap < 8 { 8 } else { init_cap }
  }
  let cnt0 = if m >= 1 { FixedArray::make(cap, 0) } else { [] }
  let sum0 = if m >= 1 && agg_needs_sum(aggs[0]) {
    FixedArray::make(cap, 0.0)
  } else {
    []
  }
  let cnt1 = if m >= 2 { FixedArray::make(cap, 0) } else { [] }
  let sum1 = if m >= 2 && agg_needs_sum(aggs[1]) {
    FixedArray::make(cap, 0.0)
  } else {
    []
  }
  let cnts : Array[FixedArray[Int32]] = []
  let sums : Array[FixedArray[Double]] = []
  let ints : Array[FixedArray[Int32]] = []
  for a in 0..<m {
    cnts.push(
      if a == 0 {
        cnt0
      } else if a == 1 {
        cnt1
      } else {
        FixedArray::make(cap, 0)
      },
    )
    sums.push(
      if a == 0 {
        sum0
      } else if a == 1 {
        sum1
      } else if agg_needs_sum(aggs[a]) {
        FixedArray::make(cap, 0.0)
      } else {
        []
      },
    )
    match aggs[a] {
      HAMinInt(..) | HAMaxInt(..) | HAMinStr(..) | HAMaxStr(..) =>
        ints.push(FixedArray::make(cap, 0))
      _ => ints.push([])
    }
  }
  {
    gmode,
    aggs,
    num_g: if gmode is GScalar {
      1
    } else {
      0
    },
    cap,
    stopped: false,
    rows_pushed: 0,
    cnt0,
    sum0,
    cnt1,
    sum1,
    cnts,
    sums,
    ints,
  }
}

///|
fn HolisticAggSink::alloc_gid(self : HolisticAggSink) -> Int32 {
  let g = self.num_g
  if g >= self.cap {
    let ncap = self.cap * 2
    for a in 0..<self.aggs.length() {
      let oc = self.cnts[a]
      let nc = FixedArray::make(ncap, 0)
      for i in 0..<g {
        nc[i] = oc[i]
      }
      self.cnts[a] = nc
      if a == 0 {
        self.cnt0 = nc
      } else if a == 1 {
        self.cnt1 = nc
      }
      if self.sums[a].length() > 0 {
        let os = self.sums[a]
        let ns = FixedArray::make(ncap, 0.0)
        for i in 0..<g {
          ns[i] = os[i]
        }
        self.sums[a] = ns
        if a == 0 {
          self.sum0 = ns
        } else if a == 1 {
          self.sum1 = ns
        }
      }
      if self.ints[a].length() > 0 {
        let oi = self.ints[a]
        let ni = FixedArray::make(ncap, 0)
        for i in 0..<g {
          ni[i] = oi[i]
        }
        self.ints[a] = ni
      }
    }
    self.cap = ncap
  }
  self.num_g = g + 1
  g
}

///|
fn cv_val_at_row(
  leaf_id : Int32,
  cv : @types.ColVec,
  lnull : Bool,
  cur_rows : FixedArray[Int32],
) -> @types.Value {
  let r = cur_rows[leaf_id]
  if lnull && r < 0 {
    Null
  } else {
    cv.get_value(r)
  }
}

///|
fn HolisticAggSink::resolve_gid(
  self : HolisticAggSink,
  cur_rows : FixedArray[Int32],
) -> Int32 {
  match self.gmode {
    GScalar => 0
    GUniqueDirect1(d_lid~, leaf_id~, data~, last_d_row~, last_gid~, g_keys~) as gm => {
      let dr = cur_rows[d_lid]
      if last_gid >= 0 && last_d_row == dr {
        return last_gid
      }
      let ng = self.alloc_gid()
      gm.last_d_row = dr
      gm.last_gid = ng
      g_keys.push(data[cur_rows[leaf_id]])
      ng
    }
    GUniqueDirect2(
      d_lid~,
      leaf0~,
      d0~,
      leaf1~,
      d1~,
      last_d_row~,
      last_gid~,
      g_k0~,
      g_k1~,
    ) as gm => {
      let dr = cur_rows[d_lid]
      if last_gid >= 0 && last_d_row == dr {
        return last_gid
      }
      let ng = self.alloc_gid()
      gm.last_d_row = dr
      gm.last_gid = ng
      g_k0.push(d0[cur_rows[leaf0]])
      g_k1.push(d1[cur_rows[leaf1]])
      ng
    }
    GStrDictDirect(leaf_id~, dict_ids~, needs_seen~, seen~, ..) => {
      let did = dict_ids[cur_rows[leaf_id]]
      if needs_seen {
        seen[did] = true
      }
      did
    }
    GStrDict1(
      leaf_id~,
      leaf_null~,
      dict_ids~,
      valid~,
      has_nulls~,
      did_to_gid~,
      g_dids~,
      ..
    ) as gm => {
      let r = cur_rows[leaf_id]
      if !leaf_null && !has_nulls {
        let did = dict_ids[r]
        let g0 = did_to_gid[did]
        if g0 >= 0 {
          return g0
        }
        let ng = self.alloc_gid()
        did_to_gid[did] = ng
        g_dids.push(did)
        return ng
      }
      if (leaf_null && r < 0) ||
        (has_nulls && !@types.bitmap_is_valid(valid, r)) {
        match gm {
          GStrDict1(null_gid~, ..) =>
            if null_gid >= 0 {
              null_gid
            } else {
              let ng = self.alloc_gid()
              gm.null_gid = ng
              g_dids.push(-1)
              ng
            }
          _ => 0
        }
      } else {
        let did = dict_ids[r]
        let g0 = did_to_gid[did]
        if g0 >= 0 {
          g0
        } else {
          let ng = self.alloc_gid()
          did_to_gid[did] = ng
          g_dids.push(did)
          ng
        }
      }
    }
    GStreamInt1(
      leaf_id~,
      leaf_null~,
      data~,
      valid~,
      has_nulls~,
      max_groups~,
      g_keys~,
      g_nulls~,
      ..
    ) as gm => {
      let r = cur_rows[leaf_id]
      let is_null = (leaf_null && r < 0) ||
        (has_nulls && !@types.bitmap_is_valid(valid, r))
      let kv = if is_null { 0 } else { data[r] }
      match gm {
        GStreamInt1(has_last~, last_isnull~, last_k~, last_gid~, ..) => {
          if has_last && last_isnull == is_null && (is_null || last_k == kv) {
            return last_gid
          }
          if max_groups > 0 && self.num_g >= max_groups {
            self.stopped = true
            return -1
          }
          let ng = self.alloc_gid()
          gm.has_last = true
          gm.last_isnull = is_null
          gm.last_k = kv
          gm.last_gid = ng
          g_keys.push(kv)
          g_nulls.push(is_null)
          ng
        }
        _ => 0
      }
    }
    GHashInt1(
      leaf_id~,
      leaf_null~,
      data~,
      valid~,
      has_nulls~,
      g_keys~,
      g_nulls~,
      ..
    ) as gm => {
      let r = cur_rows[leaf_id]
      if (leaf_null && r < 0) ||
        (has_nulls && !@types.bitmap_is_valid(valid, r)) {
        match gm {
          GHashInt1(null_gid~, ..) =>
            if null_gid >= 0 {
              return null_gid
            } else {
              let ng = self.alloc_gid()
              gm.null_gid = ng
              g_keys.push(0)
              g_nulls.push(true)
              return ng
            }
          _ => return 0
        }
      }
      let kv = data[r]
      match gm {
        GHashInt1(
          ht_cap~,
          ht_keys~,
          ht_gids~,
          has_last~,
          last_k~,
          last_gid~,
          ..
        ) => {
          if has_last && last_k == kv {
            return last_gid
          }
          let mask = ht_cap - 1
          let mut hu = kv.reinterpret_as_uint()
          hu = (hu ^ (hu >> 16)) * 0x7feb352dU
          hu = (hu ^ (hu >> 15)) * 0x846ca68bU
          hu = hu ^ (hu >> 16)
          let mut idx = hu.reinterpret_as_int() & mask
          while true {
            let eg = ht_gids[idx]
            if eg < 0 {
              let ng = self.alloc_gid()
              ht_keys[idx] = kv
              ht_gids[idx] = ng
              gm.has_last = true
              gm.last_k = kv
              gm.last_gid = ng
              g_keys.push(kv)
              g_nulls.push(false)
              if self.num_g * 10 >= ht_cap * 7 {
                let ncap = ht_cap * 2
                let nmask = ncap - 1
                let nk = FixedArray::make(ncap, 0)
                let ngids = FixedArray::make(ncap, -1)
                for oi in 0..<ht_cap {
                  let og = ht_gids[oi]
                  if og >= 0 {
                    let okv = ht_keys[oi]
                    let mut nhu = okv.reinterpret_as_uint()
                    nhu = (nhu ^ (nhu >> 16)) * 0x7feb352dU
                    nhu = (nhu ^ (nhu >> 15)) * 0x846ca68bU
                    nhu = nhu ^ (nhu >> 16)
                    let mut nidx = nhu.reinterpret_as_int() & nmask
                    while ngids[nidx] >= 0 {
                      nidx = (nidx + 1) & nmask
                    }
                    nk[nidx] = okv
                    ngids[nidx] = og
                  }
                }
                gm.ht_cap = ncap
                gm.ht_keys = nk
                gm.ht_gids = ngids
              }
              return ng
            }
            if ht_keys[idx] == kv {
              gm.has_last = true
              gm.last_k = kv
              gm.last_gid = eg
              return eg
            }
            idx = (idx + 1) & mask
          }
          0
        }
        _ => 0
      }
    }
    GHashInt2(leaf0~, d0~, leaf1~, d1~, g_k0~, g_k1~, ..) as gm => {
      let k0 = d0[cur_rows[leaf0]]
      let k1 = d1[cur_rows[leaf1]]
      let ku = (k0.reinterpret_as_uint().to_uint64() << 32) |
        k1.reinterpret_as_uint().to_uint64()
      match gm {
        GHashInt2(
          ht_cap~,
          ht_keys~,
          ht_gids~,
          has_last~,
          last_u~,
          last_gid~,
          ..
        ) => {
          if has_last && last_u == ku {
            return last_gid
          }
          let mask = ht_cap - 1
          let h64 = (ku ^ (ku >> 33)) * 0xff51afd7ed558ccdUL
          let mut idx = (h64 >> 32).to_int() & mask
          while true {
            let eg = ht_gids[idx]
            if eg < 0 {
              let ng = self.alloc_gid()
              ht_keys[idx] = ku
              ht_gids[idx] = ng
              gm.has_last = true
              gm.last_u = ku
              gm.last_gid = ng
              g_k0.push(k0)
              g_k1.push(k1)
              if self.num_g * 10 >= ht_cap * 7 {
                let ncap = ht_cap * 2
                let nmask = ncap - 1
                let nk = FixedArray::make(ncap, 0UL)
                let ngids = FixedArray::make(ncap, -1)
                for oi in 0..<ht_cap {
                  let og = ht_gids[oi]
                  if og >= 0 {
                    let oku = ht_keys[oi]
                    let nh = (oku ^ (oku >> 33)) * 0xff51afd7ed558ccdUL
                    let mut nidx = (nh >> 32).to_int() & nmask
                    while ngids[nidx] >= 0 {
                      nidx = (nidx + 1) & nmask
                    }
                    nk[nidx] = oku
                    ngids[nidx] = og
                  }
                }
                gm.ht_cap = ncap
                gm.ht_keys = nk
                gm.ht_gids = ngids
              }
              return ng
            }
            if ht_keys[idx] == ku {
              gm.has_last = true
              gm.last_u = ku
              gm.last_gid = eg
              return eg
            }
            idx = (idx + 1) & mask
          }
          0
        }
        _ => 0
      }
    }
    GHash2(leaf0~, cv0~, lnull0~, leaf1~, cv1~, lnull1~, g_v0~, g_v1~, ..) as gm => {
      let v0 = cv_val_at_row(leaf0, cv0, lnull0, cur_rows)
      let v1 = cv_val_at_row(leaf1, cv1, lnull1, cur_rows)
      let h0 = @types.value_hash(v0)
      let h1 = @types.value_hash(v1)
      let ku = @types.hash_combine_u32(h0, h1).to_uint64() |
        (h0.to_uint64() << 32)
      match gm {
        GHash2(ht_cap~, ht_keys~, ht_gids~, ..) => {
          let mask = ht_cap - 1
          let h64 = (ku ^ (ku >> 33)) * 0xff51afd7ed558ccdUL
          let mut idx = (h64 >> 32).to_int() & mask
          while true {
            let eg = ht_gids[idx]
            if eg < 0 {
              let ng = self.alloc_gid()
              ht_keys[idx] = ku
              ht_gids[idx] = ng
              g_v0.push(v0)
              g_v1.push(v1)
              if self.num_g * 10 >= ht_cap * 7 {
                let ncap = ht_cap * 2
                let nmask = ncap - 1
                let nk = FixedArray::make(ncap, 0UL)
                let ngids = FixedArray::make(ncap, -1)
                for oi in 0..<ht_cap {
                  let og = ht_gids[oi]
                  if og >= 0 {
                    let oku = ht_keys[oi]
                    let nh = (oku ^ (oku >> 33)) * 0xff51afd7ed558ccdUL
                    let mut nidx = (nh >> 32).to_int() & nmask
                    while ngids[nidx] >= 0 {
                      nidx = (nidx + 1) & nmask
                    }
                    nk[nidx] = oku
                    ngids[nidx] = og
                  }
                }
                gm.ht_cap = ncap
                gm.ht_keys = nk
                gm.ht_gids = ngids
              }
              return ng
            }
            if ht_keys[idx] == ku &&
              @types.exact_key_equiv(g_v0[eg], v0) &&
              @types.exact_key_equiv(g_v1[eg], v1) {
              return eg
            }
            idx = (idx + 1) & mask
          }
          0
        }
        _ => 0
      }
    }
  }
}

///|
fn HolisticAggSink::update_one_agg(
  self : HolisticAggSink,
  a : Int32,
  gid : Int32,
  cur_rows : FixedArray[Int32],
) -> Unit {
  match self.aggs[a] {
    HACountStar => self.cnts[a][gid] += 1
    HACountCol(leaf_id~, col_vec~, leaf_null~) => {
      let r = cur_rows[leaf_id]
      if (!leaf_null || r >= 0) && col_vec.is_valid(r) {
        self.cnts[a][gid] += 1
      }
    }
    HASum(fe~, nonnull~, ..) | HAAvg(fe~, nonnull~) =>
      if nonnull {
        self.sums[a][gid] += eval_hnum_nonnull(fe, cur_rows)
        self.cnts[a][gid] += 1
      } else {
        let (fv, ok) = eval_hnum_checked(fe, cur_rows)
        if ok {
          self.sums[a][gid] += fv
          self.cnts[a][gid] += 1
        }
      }
    HAMinInt(leaf_id~, leaf_null~, data~, valid~, has_nulls~) => {
      let r = cur_rows[leaf_id]
      if (!leaf_null || r >= 0) &&
        (!has_nulls || @types.bitmap_is_valid(valid, r)) {
        let v = data[r]
        if self.cnts[a][gid] == 0 || v < self.ints[a][gid] {
          self.ints[a][gid] = v
        }
        self.cnts[a][gid] += 1
      }
    }
    HAMaxInt(leaf_id~, leaf_null~, data~, valid~, has_nulls~) => {
      let r = cur_rows[leaf_id]
      if (!leaf_null || r >= 0) &&
        (!has_nulls || @types.bitmap_is_valid(valid, r)) {
        let v = data[r]
        if self.cnts[a][gid] == 0 || v > self.ints[a][gid] {
          self.ints[a][gid] = v
        }
        self.cnts[a][gid] += 1
      }
    }
    HAMinFloat(leaf_id~, leaf_null~, data~, valid~, has_nulls~) => {
      let r = cur_rows[leaf_id]
      if (!leaf_null || r >= 0) &&
        (!has_nulls || @types.bitmap_is_valid(valid, r)) {
        let v = data[r]
        if self.cnts[a][gid] == 0 || v < self.sums[a][gid] {
          self.sums[a][gid] = v
        }
        self.cnts[a][gid] += 1
      }
    }
    HAMaxFloat(leaf_id~, leaf_null~, data~, valid~, has_nulls~) => {
      let r = cur_rows[leaf_id]
      if (!leaf_null || r >= 0) &&
        (!has_nulls || @types.bitmap_is_valid(valid, r)) {
        let v = data[r]
        if self.cnts[a][gid] == 0 || v > self.sums[a][gid] {
          self.sums[a][gid] = v
        }
        self.cnts[a][gid] += 1
      }
    }
    HAMinStr(leaf_id~, dict_ids~, valid~, has_nulls~, leaf_null~, ..) => {
      let r = cur_rows[leaf_id]
      if (!leaf_null || r >= 0) &&
        (!has_nulls || @types.bitmap_is_valid(valid, r)) {
        let did = dict_ids[r]
        if self.cnts[a][gid] == 0 || did < self.ints[a][gid] {
          self.ints[a][gid] = did
        }
        self.cnts[a][gid] += 1
      }
    }
    HAMaxStr(leaf_id~, dict_ids~, valid~, has_nulls~, leaf_null~, ..) => {
      let r = cur_rows[leaf_id]
      if (!leaf_null || r >= 0) &&
        (!has_nulls || @types.bitmap_is_valid(valid, r)) {
        let did = dict_ids[r]
        if self.cnts[a][gid] == 0 || did > self.ints[a][gid] {
          self.ints[a][gid] = did
        }
        self.cnts[a][gid] += 1
      }
    }
  }
}

///|
fn HolisticAggSink::update_aggs_at_gid(
  self : HolisticAggSink,
  gid : Int32,
  cur_rows : FixedArray[Int32],
) -> Unit {
  let m = self.aggs.length()
  if m == 1 {
    match self.aggs[0] {
      HACountStar => self.cnt0[gid] += 1
      HASum(fe~, nonnull=true, ..) | HAAvg(fe~, nonnull=true) => {
        self.sum0[gid] += eval_hnum_nonnull(fe, cur_rows)
        self.cnt0[gid] += 1
      }
      _ => self.update_one_agg(0, gid, cur_rows)
    }
  } else if m == 2 {
    match (self.aggs[0], self.aggs[1]) {
      (HACountStar, HASum(fe~, nonnull=true, ..))
      | (HACountStar, HAAvg(fe~, nonnull=true)) => {
        self.cnt0[gid] += 1
        self.sum1[gid] += eval_hnum_nonnull(fe, cur_rows)
        self.cnt1[gid] += 1
      }
      (HASum(fe~, nonnull=true, ..), HACountStar) => {
        self.sum0[gid] += eval_hnum_nonnull(fe, cur_rows)
        self.cnt0[gid] += 1
        self.cnt1[gid] += 1
      }
      (HACountStar, HACountCol(leaf_id~, col_vec~, leaf_null~)) => {
        self.cnt0[gid] += 1
        let r = cur_rows[leaf_id]
        if (!leaf_null || r >= 0) && col_vec.is_valid(r) {
          self.cnt1[gid] += 1
        }
      }
      _ => {
        self.update_one_agg(0, gid, cur_rows)
        self.update_one_agg(1, gid, cur_rows)
      }
    }
  } else {
    for a in 0..<m {
      self.update_one_agg(a, gid, cur_rows)
    }
  }
}

///|
fn HolisticAggSink::add_mult_at_gid(
  self : HolisticAggSink,
  gid : Int32,
  mult : Int32,
  cur_rows : FixedArray[Int32],
) -> Unit {
  if mult <= 1 {
    self.update_aggs_at_gid(gid, cur_rows)
    return
  }
  let m = self.aggs.length()
  let mf = mult.to_double()
  if m == 1 {
    match self.aggs[0] {
      HACountStar => self.cnt0[gid] += mult
      HASum(fe~, nonnull=true, ..) => {
        self.sum0[gid] += eval_hnum_nonnull(fe, cur_rows) * mf
        self.cnt0[gid] += mult
      }
      HAAvg(fe~, nonnull=true) => {
        self.sum0[gid] += eval_hnum_nonnull(fe, cur_rows) * mf
        self.cnt0[gid] += mult
      }
      _ =>
        for _ in 0..<mult {
          self.update_one_agg(0, gid, cur_rows)
        }
    }
  } else {
    for a in 0..<m {
      match self.aggs[a] {
        HACountStar => self.cnts[a][gid] += mult
        HASum(fe~, nonnull=true, ..) | HAAvg(fe~, nonnull=true) => {
          self.sums[a][gid] += eval_hnum_nonnull(fe, cur_rows) * mf
          self.cnts[a][gid] += mult
        }
        _ =>
          for _ in 0..<mult {
            self.update_one_agg(a, gid, cur_rows)
          }
      }
    }
  }
}

///|
fn HolisticAggSink::push_tuple(
  self : HolisticAggSink,
  cur_rows : FixedArray[Int32],
) -> Unit {
  self.rows_pushed += 1
  let gid = self.resolve_gid(cur_rows)
  if gid < 0 {
    return
  }
  self.update_aggs_at_gid(gid, cur_rows)
}

///|
fn HolisticAggSink::group_hoistable_over_csr(
  self : HolisticAggSink,
  csr_leaf_id : Int32,
  csr_base_col : Int32,
  g_base0 : Int32,
  g_base1 : Int32,
) -> Bool {
  match self.gmode {
    GScalar | GUniqueDirect1(..) | GUniqueDirect2(..) => true
    GStrDictDirect(leaf_id~, ..)
    | GStrDict1(leaf_id~, ..)
    | GStreamInt1(leaf_id~, ..)
    | GHashInt1(leaf_id~, ..) =>
      leaf_id != csr_leaf_id || g_base0 == csr_base_col
    GHashInt2(leaf0~, leaf1~, ..) | GHash2(leaf0~, leaf1~, ..) =>
      (leaf0 != csr_leaf_id || g_base0 == csr_base_col) &&
      (leaf1 != csr_leaf_id || g_base1 == csr_base_col)
  }
}

///|
/// ZoneMap-guided 1-pass `Semi`/`Anti` 64-bit bitset builder (`Q04`, `Q05`).
fn collect_semi_bitset(
  right_node : @plan.HJoinNodeIR,
  r_key_leaf : Int32,
  r_key_base : Int32,
  leaves : Array[HLeafBound],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> (Int32, Int32, Int32, Bool, FixedArray[UInt64])? raise @types.SqlOptError {
  let steps : Array[HLinearStep] = []
  let (dleaf, kh) = match
    compile_join_pipeline(right_node, false, leaves, steps, catalog, stats) {
    Some(x) => x
    None => return None
  }
  if dleaf.always_false || dleaf.s0 >= dleaf.e0 {
    return Some((0, 0, -1, false, []))
  }
  let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
  if s0 >= e0 {
    return Some((0, 0, -1, false, []))
  }

  let (ok_k, kd, kv, kn) = unpack_int_col_vec(
    leaves[r_key_leaf].ct.cols[r_key_base],
  )
  if !ok_k {
    return None
  }

  // 1-Pass ZoneMap-allocated direct bitset when single-leaf (`Q04`, `Q05`)!
  if steps.is_empty() && r_key_leaf == dleaf.leaf_id {
    let (zm_ok, zmin, zmax) = get_leaf_key_zonemap(dleaf, r_key_base)
    if zm_ok {
      let zspan64 = zmax.to_int64() - zmin.to_int64()
      if zspan64 >= 0L && zspan64 <= 65536L {
        let kwords = @types.valid_word_count(zspan64.to_int() + 1)
        let kbits = FixedArray::make(kwords, 0UL)
        let mut b0 = 0UL
        let mut b1 = 0UL
        let use_reg = kwords <= 2
        let mut act_min = 0x7fffffff
        let mut act_max = -0x7fffffff - 1
        let mut any = false
        let mut built_cnt = 0
        let nfp = dleaf.preds.length()
        if nfp == 0 && kh is None && !kn {
          stats.rows_scanned += @types.valid_word_count(e0 - s0)
          stats.logical_rows_scanned += e0 - s0
          for r in s0..<e0 {
            let v = kd[r]
            if v < act_min {
              act_min = v
            }
            if v > act_max {
              act_max = v
            }
            let d = v - zmin
            if use_reg {
              if d < 64 {
                b0 = b0 | (1UL << d)
              } else {
                b1 = b1 | (1UL << (d - 64))
              }
            } else {
              kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
            }
            any = true
            built_cnt += 1
          }
        } else if nfp == 1 && kh is None && !kn {
          let bp0 = dleaf.preds[0]
          let syns = dleaf.ct.synopses
          match bp0 {
            BPIntConst(data=pda, has_nulls=false, op=pop, rhs=prhs, ..) => {
              let mut base = s0 >> 6 << 6
              while base < e0 {
                let z = check_bound_pred_synopsis(bp0, syns, base >> 6)
                if z >= 0 {
                  stats.rows_scanned += 1
                  let b_lo = if s0 > base { s0 } else { base }
                  let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
                  stats.logical_rows_scanned += b_hi - b_lo
                  if z > 0 {
                    for r in b_lo..<b_hi {
                      let v = kd[r]
                      if v < act_min {
                        act_min = v
                      }
                      if v > act_max {
                        act_max = v
                      }
                      let d = v - zmin
                      if use_reg {
                        if d < 64 {
                          b0 = b0 | (1UL << d)
                        } else {
                          b1 = b1 | (1UL << (d - 64))
                        }
                      } else {
                        kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
                      }
                      any = true
                      built_cnt += 1
                    }
                  } else {
                    match pop {
                      Ge =>
                        for r in b_lo..<b_hi {
                          if pda[r] >= prhs {
                            let v = kd[r]
                            if v < act_min {
                              act_min = v
                            }
                            if v > act_max {
                              act_max = v
                            }
                            let d = v - zmin
                            if use_reg {
                              if d < 64 {
                                b0 = b0 | (1UL << d)
                              } else {
                                b1 = b1 | (1UL << (d - 64))
                              }
                            } else {
                              kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
                            }
                            any = true
                            built_cnt += 1
                          }
                        }
                      Gt =>
                        for r in b_lo..<b_hi {
                          if pda[r] > prhs {
                            let v = kd[r]
                            if v < act_min {
                              act_min = v
                            }
                            if v > act_max {
                              act_max = v
                            }
                            let d = v - zmin
                            if use_reg {
                              if d < 64 {
                                b0 = b0 | (1UL << d)
                              } else {
                                b1 = b1 | (1UL << (d - 64))
                              }
                            } else {
                              kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
                            }
                            any = true
                            built_cnt += 1
                          }
                        }
                      Le =>
                        for r in b_lo..<b_hi {
                          if pda[r] <= prhs {
                            let v = kd[r]
                            if v < act_min {
                              act_min = v
                            }
                            if v > act_max {
                              act_max = v
                            }
                            let d = v - zmin
                            if use_reg {
                              if d < 64 {
                                b0 = b0 | (1UL << d)
                              } else {
                                b1 = b1 | (1UL << (d - 64))
                              }
                            } else {
                              kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
                            }
                            any = true
                            built_cnt += 1
                          }
                        }
                      Lt =>
                        for r in b_lo..<b_hi {
                          if pda[r] < prhs {
                            let v = kd[r]
                            if v < act_min {
                              act_min = v
                            }
                            if v > act_max {
                              act_max = v
                            }
                            let d = v - zmin
                            if use_reg {
                              if d < 64 {
                                b0 = b0 | (1UL << d)
                              } else {
                                b1 = b1 | (1UL << (d - 64))
                              }
                            } else {
                              kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
                            }
                            any = true
                            built_cnt += 1
                          }
                        }
                      Eq =>
                        for r in b_lo..<b_hi {
                          if pda[r] == prhs {
                            let v = kd[r]
                            if v < act_min {
                              act_min = v
                            }
                            if v > act_max {
                              act_max = v
                            }
                            let d = v - zmin
                            if use_reg {
                              if d < 64 {
                                b0 = b0 | (1UL << d)
                              } else {
                                b1 = b1 | (1UL << (d - 64))
                              }
                            } else {
                              kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
                            }
                            any = true
                            built_cnt += 1
                          }
                        }
                      _ =>
                        for r in b_lo..<b_hi {
                          if eval_int_cmp(pop, pda[r], prhs) {
                            let v = kd[r]
                            if v < act_min {
                              act_min = v
                            }
                            if v > act_max {
                              act_max = v
                            }
                            let d = v - zmin
                            if use_reg {
                              if d < 64 {
                                b0 = b0 | (1UL << d)
                              } else {
                                b1 = b1 | (1UL << (d - 64))
                              }
                            } else {
                              kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
                            }
                            any = true
                            built_cnt += 1
                          }
                        }
                    }
                  }
                }
                base += 64
              }
            }
            BPStrEq(dict_ids=pdi, has_nulls=false, dict_id=pdid, ..) => {
              let mut base = s0 >> 6 << 6
              while base < e0 {
                let z = check_bound_pred_synopsis(bp0, syns, base >> 6)
                if z >= 0 {
                  stats.rows_scanned += 1
                  let b_lo = if s0 > base { s0 } else { base }
                  let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
                  stats.logical_rows_scanned += b_hi - b_lo
                  for r in b_lo..<b_hi {
                    if z > 0 || pdi[r] == pdid {
                      let v = kd[r]
                      if v < act_min {
                        act_min = v
                      }
                      if v > act_max {
                        act_max = v
                      }
                      let d = v - zmin
                      if use_reg {
                        if d < 64 {
                          b0 = b0 | (1UL << d)
                        } else {
                          b1 = b1 | (1UL << (d - 64))
                        }
                      } else {
                        kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
                      }
                      any = true
                      built_cnt += 1
                    }
                  }
                }
                base += 64
              }
            }
            _ => {
              let blk_sel = FixedArray::make(64, 0)
              let mut base = s0 >> 6 << 6
              while base < e0 {
                let cnt = fill_blk_sel(
                  dleaf, kh, base, s0, e0, blk_sel, catalog, stats,
                )
                for i in 0..<cnt {
                  let r = blk_sel[i]
                  let v = kd[r]
                  if v < act_min {
                    act_min = v
                  }
                  if v > act_max {
                    act_max = v
                  }
                  let d = v - zmin
                  if use_reg {
                    if d < 64 {
                      b0 = b0 | (1UL << d)
                    } else {
                      b1 = b1 | (1UL << (d - 64))
                    }
                  } else {
                    kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
                  }
                  any = true
                  built_cnt += 1
                }
                base += 64
              }
            }
          }
        } else {
          let blk_sel = FixedArray::make(64, 0)
          let mut base = s0 >> 6 << 6
          while base < e0 {
            if nfp == 0 && kh is None {
              stats.rows_scanned += 1
              let b_lo = if s0 > base { s0 } else { base }
              let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
              stats.logical_rows_scanned += b_hi - b_lo
              for r in b_lo..<b_hi {
                if !kn || @types.bitmap_is_valid(kv, r) {
                  let v = kd[r]
                  if v < act_min {
                    act_min = v
                  }
                  if v > act_max {
                    act_max = v
                  }
                  let d = v - zmin
                  if use_reg {
                    if d < 64 {
                      b0 = b0 | (1UL << d)
                    } else {
                      b1 = b1 | (1UL << (d - 64))
                    }
                  } else {
                    kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
                  }
                  any = true
                  built_cnt += 1
                }
              }
            } else {
              let cnt = fill_blk_sel(
                dleaf, kh, base, s0, e0, blk_sel, catalog, stats,
              )
              for i in 0..<cnt {
                let r = blk_sel[i]
                if !kn || @types.bitmap_is_valid(kv, r) {
                  let v = kd[r]
                  if v < act_min {
                    act_min = v
                  }
                  if v > act_max {
                    act_max = v
                  }
                  let d = v - zmin
                  if use_reg {
                    if d < 64 {
                      b0 = b0 | (1UL << d)
                    } else {
                      b1 = b1 | (1UL << (d - 64))
                    }
                  } else {
                    kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
                  }
                  any = true
                  built_cnt += 1
                }
              }
            }
            base += 64
          }
        }
        if !any {
          return Some((0, 0, -1, false, []))
        }
        if use_reg {
          kbits[0] = b0
          if kwords == 2 {
            kbits[1] = b1
          }
        }
        stats.hash_builds += 1
        stats.logical_hash_builds += built_cnt
        return Some((zmin, act_min, act_max, true, kbits))
      }
    }
  }

  let col = HBuildCollector::new(r_key_leaf, kd, kv, kn, [], e0 - s0)
  let build_cr = FixedArray::make(leaves.length(), -1)
  let blk_sel = FixedArray::make(64, 0)
  let mut base = s0 >> 6 << 6
  while base < e0 {
    let cnt = fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
    for i in 0..<cnt {
      build_cr[dleaf.leaf_id] = blk_sel[i]
      if steps.is_empty() {
        col.push(build_cr)
      } else {
        stats.logical_hash_probes += steps.length()
        exec_steps_for_build(0, steps, build_cr, col, catalog, stats)
      }
    }
    base += 64
  }
  flush_linear_csr_stats(steps, stats)
  if col.count == 0 {
    return Some((0, 0, -1, false, []))
  }
  let span64 = col.max_k.to_int64() - col.min_k.to_int64()
  if span64 < 0L || span64 > 65536L {
    return None
  }
  stats.hash_builds += 1
  stats.logical_hash_builds += col.count
  let kwords = @types.valid_word_count(span64.to_int() + 1)
  let kbits = FixedArray::make(kwords, 0UL)
  for i in 0..<col.count {
    let d = col.keys[i] - col.min_k
    kbits[d >> 6] = kbits[d >> 6] | (1UL << (d & 63))
  }
  Some((col.min_k, col.min_k, col.max_k, true, kbits))
}

///|
priv struct HBuildCollector {
  key_leaf : Int32
  key_data : FixedArray[Int32]
  key_valid : FixedArray[UInt64]
  key_nulls : Bool
  live_leaves : FixedArray[Int32]
  mut count : Int32
  mut cap : Int32
  mut min_k : Int32
  mut max_k : Int32
  mut keys : FixedArray[Int32]
  mut rows : FixedArray[Int32]
}

///|
fn HBuildCollector::new(
  key_leaf : Int32,
  key_data : FixedArray[Int32],
  key_valid : FixedArray[UInt64],
  key_nulls : Bool,
  live_leaves : FixedArray[Int32],
  init_cap : Int32,
) -> HBuildCollector {
  let cap = if init_cap < 16 { 16 } else { init_cap }
  let m = live_leaves.length()
  {
    key_leaf,
    key_data,
    key_valid,
    key_nulls,
    live_leaves,
    count: 0,
    cap,
    min_k: 0x7fffffff,
    max_k: -0x7fffffff - 1,
    keys: FixedArray::make(cap, 0),
    rows: if m > 0 {
      FixedArray::make(cap * m, 0)
    } else {
      []
    },
  }
}

///|
fn HBuildCollector::push(
  self : HBuildCollector,
  cur_rows : FixedArray[Int32],
) -> Unit {
  let r = cur_rows[self.key_leaf]
  if r < 0 || (self.key_nulls && !@types.bitmap_is_valid(self.key_valid, r)) {
    return
  }
  let kv = self.key_data[r]
  if kv < self.min_k {
    self.min_k = kv
  }
  if kv > self.max_k {
    self.max_k = kv
  }
  let idx = self.count
  let m = self.live_leaves.length()
  if idx >= self.cap {
    let ncap = self.cap * 2
    let nk = FixedArray::make(ncap, 0)
    for i in 0..<idx {
      nk[i] = self.keys[i]
    }
    self.keys = nk
    if m > 0 {
      let nr = FixedArray::make(ncap * m, 0)
      for i in 0..<(idx * m) {
        nr[i] = self.rows[i]
      }
      self.rows = nr
    }
    self.cap = ncap
  }
  self.keys[idx] = kv
  for j in 0..<m {
    self.rows[idx * m + j] = cur_rows[self.live_leaves[j]]
  }
  self.count = idx + 1
}

///|
fn HBuildCollector::finalize(self : HBuildCollector) -> HBuiltLookup? {
  if self.count == 0 {
    return Some(EmptyLookup)
  }
  let span64 = self.max_k.to_int64() - self.min_k.to_int64()
  if span64 < 0L || span64 > 65536L {
    return None
  }
  let span = span64.to_int()
  let m = self.live_leaves.length()
  if m == 0 {
    let dir_mult = FixedArray::make(span + 1, 0)
    let mut max_mult = 0
    for i in 0..<self.count {
      let d = self.keys[i] - self.min_k
      let nm = dir_mult[d] + 1
      dir_mult[d] = nm
      if nm > max_mult {
        max_mult = nm
      }
    }
    return Some(
      DirFilter(
        base_k=self.min_k,
        min_k=self.min_k,
        max_k=self.max_k,
        max_mult~,
        dir_mult~,
      ),
    )
  }
  if m == 1 {
    let dir_row = FixedArray::make(span + 1, -1)
    let mut has_dup = false
    for i in 0..<self.count {
      if self.rows[i] < 0 {
        has_dup = true
        break
      }
      let d = self.keys[i] - self.min_k
      if dir_row[d] >= 0 {
        has_dup = true
        break
      }
      dir_row[d] = self.rows[i]
    }
    if !has_dup {
      return Some(
        DirMap1(
          base_k=self.min_k,
          min_k=self.min_k,
          max_k=self.max_k,
          live_leaf=self.live_leaves[0],
          dir_row~,
        ),
      )
    }
  }
  let dir_head = FixedArray::make(span + 1, -1)
  let next_eid = FixedArray::make(self.count, -1)
  let mut i = self.count - 1
  while i >= 0 {
    let d = self.keys[i] - self.min_k
    next_eid[i] = dir_head[d]
    dir_head[d] = i
    i -= 1
  }
  Some(
    DirChain(
      base_k=self.min_k,
      min_k=self.min_k,
      max_k=self.max_k,
      live_leaves=self.live_leaves,
      dir_head~,
      next_eid~,
      entry_rows=self.rows,
    ),
  )
}

///|
fn exec_steps_for_build(
  si : Int32,
  steps : Array[HLinearStep],
  cur_rows : FixedArray[Int32],
  col : HBuildCollector,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Unit raise @types.SqlOptError {
  if si >= steps.length() {
    col.push(cur_rows)
    return
  }
  let step = steps[si]
  if step.is_strict_1to1() {
    if eval_1to1_step(step, cur_rows, catalog, stats) {
      exec_steps_for_build(si + 1, steps, cur_rows, col, catalog, stats)
    }
    return
  }
  match step {
    LProbePK(
      is_left_join=true,
      key_leaf~,
      key_data~,
      key_valid~,
      key_nulls~,
      pk_leaf~,
      min_key~,
      max_key~,
      is_dense_id~,
      row_of_key~,
      right_all_leaves~,
    ) => {
      let kr = cur_rows[key_leaf]
      let mut pr = -1
      if kr >= 0 && (!key_nulls || @types.bitmap_is_valid(key_valid, kr)) {
        let kv = key_data[kr]
        if kv >= min_key && kv <= max_key {
          let off = if min_key >= -1000000000 && max_key <= 1000000000 {
            @verified.direct_hash_offset_safe(kv, min_key, max_key)
          } else {
            kv - min_key
          }
          let cand = if is_dense_id { off } else { row_of_key[off] }
          if cand >= pk_leaf.s0 &&
            cand < pk_leaf.e0 &&
            (
              pk_leaf.preds.is_empty() ||
              eval_bound_preds_row(pk_leaf, cand, catalog, stats)
            ) {
            pr = cand
          }
        }
      }
      if pr >= 0 {
        cur_rows[pk_leaf.leaf_id] = pr
      } else {
        for rl in right_all_leaves {
          cur_rows[rl] = -1
        }
      }
      exec_steps_for_build(si + 1, steps, cur_rows, col, catalog, stats)
    }
    LProbeCSR(key_leaf~, key_data~, key_valid~, key_nulls~, csr_leaf~, csr~, ..) as cn => {
      if csr_leaf.always_false || csr_leaf.s0 >= csr_leaf.e0 {
        return
      }
      let kr = cur_rows[key_leaf]
      if kr < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, kr)) {
        return
      }
      let kv = key_data[kr]
      if kv < csr.min_key || kv > csr.max_key {
        return
      }
      let kd = kv - csr.min_key
      let mut r_lo = csr.offsets[kd]
      let mut r_hi = csr.offsets[kd + 1]
      if r_lo < csr_leaf.s0 {
        r_lo = csr_leaf.s0
      }
      if r_hi > csr_leaf.e0 {
        r_hi = csr_leaf.e0
      }
      if r_lo >= r_hi {
        return
      }
      cn.touched_runs += 1
      let no_p = csr_leaf.preds.is_empty()
      for r in r_lo..<r_hi {
        if no_p || eval_bound_preds_row(csr_leaf, r, catalog, stats) {
          cur_rows[csr_leaf.leaf_id] = r
          exec_steps_for_build(si + 1, steps, cur_rows, col, catalog, stats)
        }
      }
    }
    LProbeUnclusteredCSR(
      is_left_join~,
      key_leaf~,
      key_data~,
      key_valid~,
      key_nulls~,
      u_leaf~,
      ucsr~,
      right_all_leaves~,
      ..
    ) as un => {
      let kr = cur_rows[key_leaf]
      let mut emitted = false
      if !u_leaf.always_false &&
        u_leaf.s0 < u_leaf.e0 &&
        kr >= 0 &&
        (!key_nulls || @types.bitmap_is_valid(key_valid, kr)) {
        let kv = key_data[kr]
        if kv >= ucsr.min_key && kv <= ucsr.max_key {
          let kd = kv - ucsr.min_key
          let p_lo = ucsr.offsets[kd]
          let p_hi = ucsr.offsets[kd + 1]
          if p_lo < p_hi {
            un.touched_runs += 1
            let rids = ucsr.row_ids
            let s0 = u_leaf.s0
            let e0 = u_leaf.e0
            let no_p = u_leaf.preds.is_empty()
            for pi in p_lo..<p_hi {
              let r = rids[pi]
              if r >= s0 &&
                r < e0 &&
                (no_p || eval_bound_preds_row(u_leaf, r, catalog, stats)) {
                cur_rows[u_leaf.leaf_id] = r
                emitted = true
                exec_steps_for_build(
                  si + 1,
                  steps,
                  cur_rows,
                  col,
                  catalog,
                  stats,
                )
              }
            }
          }
        }
      }
      if !emitted && is_left_join {
        for rl in right_all_leaves {
          cur_rows[rl] = -1
        }
        exec_steps_for_build(si + 1, steps, cur_rows, col, catalog, stats)
      }
    }
    LHashLookup(
      is_left_join~,
      key_leaf~,
      key_data~,
      key_valid~,
      key_nulls~,
      lookup~,
      right_all_leaves~,
    ) => {
      let kr = cur_rows[key_leaf]
      let ok = kr >= 0 && (!key_nulls || @types.bitmap_is_valid(key_valid, kr))
      let kv = if ok { key_data[kr] } else { 0 }
      match lookup {
        EmptyLookup =>
          if is_left_join {
            for rl in right_all_leaves {
              cur_rows[rl] = -1
            }
            exec_steps_for_build(si + 1, steps, cur_rows, col, catalog, stats)
          }
        DirFilter(base_k~, min_k~, max_k~, dir_mult~, ..) => {
          let mult = if ok && kv >= min_k && kv <= max_k {
            dir_mult[kv - base_k]
          } else {
            0
          }
          if mult > 0 {
            if is_left_join {
              for rl in right_all_leaves {
                cur_rows[rl] = 0
              }
            }
            for _ in 0..<mult {
              exec_steps_for_build(si + 1, steps, cur_rows, col, catalog, stats)
            }
          } else if is_left_join {
            for rl in right_all_leaves {
              cur_rows[rl] = -1
            }
            exec_steps_for_build(si + 1, steps, cur_rows, col, catalog, stats)
          }
        }
        DirMap1(base_k~, min_k~, max_k~, live_leaf~, dir_row~) => {
          let br = if ok && kv >= min_k && kv <= max_k {
            dir_row[kv - base_k]
          } else {
            -1
          }
          if br >= 0 {
            cur_rows[live_leaf] = br
            exec_steps_for_build(si + 1, steps, cur_rows, col, catalog, stats)
          } else if is_left_join {
            for rl in right_all_leaves {
              cur_rows[rl] = -1
            }
            exec_steps_for_build(si + 1, steps, cur_rows, col, catalog, stats)
          }
        }
        DirChain(
          base_k~,
          min_k~,
          max_k~,
          live_leaves~,
          dir_head~,
          next_eid~,
          entry_rows~,
        ) => {
          let mut eid = if ok && kv >= min_k && kv <= max_k {
            dir_head[kv - base_k]
          } else {
            -1
          }
          if eid >= 0 {
            let m = live_leaves.length()
            while eid >= 0 {
              let base_off = eid * m
              for j in 0..<m {
                cur_rows[live_leaves[j]] = entry_rows[base_off + j]
              }
              exec_steps_for_build(si + 1, steps, cur_rows, col, catalog, stats)
              eid = @verified.hash_chain_step_terminates(
                eid,
                next_eid,
                next_eid.length(),
              )
            }
          } else if is_left_join {
            for rl in right_all_leaves {
              cur_rows[rl] = -1
            }
            exec_steps_for_build(si + 1, steps, cur_rows, col, catalog, stats)
          }
        }
      }
    }
    _ => ()
  }
}

///|
/// ZoneMap-guided 1-pass `DirFilter` / `DirMap1` direct builder (zero `HBuildCollector`
/// on 0-step and 1-step dimension hierarchies!).
fn build_lookup_from_node(
  build_node : @plan.HJoinNodeIR,
  b_key_leaf : Int32,
  b_key_base : Int32,
  live_fa : FixedArray[Int32],
  leaves : Array[HLeafBound],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> HBuiltLookup? raise @types.SqlOptError {
  let steps : Array[HLinearStep] = []
  let (dleaf, kh) = match
    compile_join_pipeline(build_node, false, leaves, steps, catalog, stats) {
    Some(x) => x
    None => return None
  }
  if dleaf.always_false || dleaf.s0 >= dleaf.e0 {
    return Some(EmptyLookup)
  }
  let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
  if s0 >= e0 {
    return Some(EmptyLookup)
  }
  let (ok_k, kd, kv, kn) = unpack_int_col_vec(
    leaves[b_key_leaf].ct.cols[b_key_base],
  )
  if !ok_k {
    return None
  }
  let nsteps = steps.length()
  let m_live = live_fa.length()

  // Fast 1-pass ZoneMap-allocated build when `nsteps <= 1` and `m_live <= 1`:
  if nsteps <= 1 && m_live <= 1 {
    let (zm_ok, zmin, zmax) = get_leaf_key_zonemap(
      leaves[b_key_leaf],
      b_key_base,
    )
    if zm_ok {
      let zspan64 = zmax.to_int64() - zmin.to_int64()
      if zspan64 >= 0L && zspan64 <= 65536L {
        let zspan = zspan64.to_int()
        let (st_ok, kl0, kd0, kv0, kn0, bk0, mn0, mx0, is_map0, lv0, arr0) : (
          Bool,
          Int32,
          FixedArray[Int32],
          FixedArray[UInt64],
          Bool,
          Int32,
          Int32,
          Int32,
          Bool,
          Int32,
          FixedArray[Int32],
        ) = if nsteps == 0 {
          (true, 0, [], [], false, 0, 0, -1, false, -1, [])
        } else {
          match steps[0] {
            LHashLookup(
              is_left_join=false,
              key_leaf~,
              key_data~,
              key_valid~,
              key_nulls~,
              lookup=DirFilter(base_k~, min_k~, max_k~, max_mult=1, dir_mult~),
              ..
            ) =>
              (
                true, key_leaf, key_data, key_valid, key_nulls, base_k, min_k, max_k,
                false, -1, dir_mult,
              )
            LHashLookup(
              is_left_join=false,
              key_leaf~,
              key_data~,
              key_valid~,
              key_nulls~,
              lookup=DirMap1(base_k~, min_k~, max_k~, live_leaf~, dir_row~),
              ..
            ) =>
              (
                true, key_leaf, key_data, key_valid, key_nulls, base_k, min_k, max_k,
                true, live_leaf, dir_row,
              )
            LProbePK(
              is_left_join=false,
              key_leaf~,
              key_data~,
              key_valid~,
              key_nulls~,
              pk_leaf~,
              min_key~,
              max_key~,
              is_dense_id~,
              row_of_key~,
              ..
            ) => {
              let pspan64 = max_key.to_int64() - min_key.to_int64()
              if pk_leaf.always_false || pk_leaf.s0 >= pk_leaf.e0 {
                return Some(EmptyLookup)
              } else if pspan64 >= 0L && pspan64 <= 4096L {
                let pspan = pspan64.to_int()
                let pk_dir = FixedArray::make(pspan + 1, -1)
                let pk_no_p = pk_leaf.preds.is_empty()
                stats.rows_scanned += ((pk_leaf.e0 - 1) >> 6) -
                  (pk_leaf.s0 >> 6) +
                  1
                stats.logical_rows_scanned += pk_leaf.e0 - pk_leaf.s0
                let mut any_pk = false
                for d in 0..<=pspan {
                  let pr = if is_dense_id { d } else { row_of_key[d] }
                  if pr >= pk_leaf.s0 &&
                    pr < pk_leaf.e0 &&
                    (
                      pk_no_p ||
                      eval_bound_preds_row(pk_leaf, pr, catalog, stats)
                    ) {
                    pk_dir[d] = pr
                    any_pk = true
                  }
                }
                if !any_pk {
                  return Some(EmptyLookup)
                }
                (
                  true,
                  key_leaf,
                  key_data,
                  key_valid,
                  key_nulls,
                  min_key,
                  min_key,
                  max_key,
                  true,
                  pk_leaf.leaf_id,
                  pk_dir,
                )
              } else {
                (false, 0, [], [], false, 0, 0, -1, false, -1, [])
              }
            }
            _ => (false, 0, [], [], false, 0, 0, -1, false, -1, [])
          }
        }
        if st_ok {
          let d_no_preds = dleaf.preds.is_empty()
          let nfp = dleaf.preds.length()
          let syns = dleaf.ct.synopses
          let live_lid = if m_live == 1 { live_fa[0] } else { -1 }
          let fast_st1 = nsteps == 1 &&
            kl0 == dleaf.leaf_id &&
            b_key_leaf == dleaf.leaf_id &&
            !kn0 &&
            !kn &&
            (
              m_live == 0 ||
              live_lid == dleaf.leaf_id ||
              (is_map0 && live_lid == lv0)
            )
          let single_pred_tag = if nsteps == 0 && nfp == 1 && kh is None && !kn {
            match dleaf.preds[0] {
              BPStrEq(has_nulls=false, ..) => 1
              BPIntConst(has_nulls=false, ..) => 2
              BPFloatConst(has_nulls=false, ..) => 3
              _ => 0
            }
          } else {
            0
          }
          if m_live == 0 {
            let dir_mult = FixedArray::make(zspan + 1, 0)
            let mut max_mult = 0
            let mut act_min = 0x7fffffff
            let mut act_max = -0x7fffffff - 1
            let mut any = false
            let mut built_cnt = 0
            if nsteps == 0 && d_no_preds && kh is None && !kn {
              stats.rows_scanned += ((e0 - 1) >> 6) - (s0 >> 6) + 1
              stats.logical_rows_scanned += e0 - s0
              for r in s0..<e0 {
                let bkv = kd[r]
                if bkv < act_min {
                  act_min = bkv
                }
                if bkv > act_max {
                  act_max = bkv
                }
                let d = bkv - zmin
                let nm = dir_mult[d] + 1
                dir_mult[d] = nm
                if nm > max_mult {
                  max_mult = nm
                }
                any = true
                built_cnt += 1
              }
            } else if single_pred_tag != 0 {
              let bp0 = dleaf.preds[0]
              let mut base = s0 >> 6 << 6
              while base < e0 {
                let z = check_bound_pred_synopsis(bp0, syns, base >> 6)
                if z >= 0 {
                  stats.rows_scanned += 1
                  let b_lo = if s0 > base { s0 } else { base }
                  let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
                  stats.logical_rows_scanned += b_hi - b_lo
                  match bp0 {
                    BPStrEq(dict_ids=pdi, dict_id=pdid, ..) =>
                      for r in b_lo..<b_hi {
                        if z > 0 || pdi[r] == pdid {
                          let bkv = kd[r]
                          if bkv < act_min {
                            act_min = bkv
                          }
                          if bkv > act_max {
                            act_max = bkv
                          }
                          let d = bkv - zmin
                          let nm = dir_mult[d] + 1
                          dir_mult[d] = nm
                          if nm > max_mult {
                            max_mult = nm
                          }
                          any = true
                          built_cnt += 1
                        }
                      }
                    BPIntConst(data=pda, op=pop, rhs=prhs, ..) =>
                      for r in b_lo..<b_hi {
                        if z > 0 || eval_int_cmp(pop, pda[r], prhs) {
                          let bkv = kd[r]
                          if bkv < act_min {
                            act_min = bkv
                          }
                          if bkv > act_max {
                            act_max = bkv
                          }
                          let d = bkv - zmin
                          let nm = dir_mult[d] + 1
                          dir_mult[d] = nm
                          if nm > max_mult {
                            max_mult = nm
                          }
                          any = true
                          built_cnt += 1
                        }
                      }
                    BPFloatConst(data=pda, op=pop, rhs=prhs, ..) =>
                      for r in b_lo..<b_hi {
                        if z > 0 || eval_float_cmp(pop, pda[r], prhs) {
                          let bkv = kd[r]
                          if bkv < act_min {
                            act_min = bkv
                          }
                          if bkv > act_max {
                            act_max = bkv
                          }
                          let d = bkv - zmin
                          let nm = dir_mult[d] + 1
                          dir_mult[d] = nm
                          if nm > max_mult {
                            max_mult = nm
                          }
                          any = true
                          built_cnt += 1
                        }
                      }
                    _ => ()
                  }
                }
                base += 64
              }
            } else if fast_st1 && d_no_preds {
              let mut base = s0 >> 6 << 6
              while base < e0 {
                if check_word_kr_bound(kh, syns, base >> 6) {
                  stats.rows_scanned += 1
                  let b_lo = if s0 > base { s0 } else { base }
                  let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
                  stats.logical_rows_scanned += b_hi - b_lo
                  for r in b_lo..<b_hi {
                    let v0 = kd0[r]
                    if v0 < mn0 || v0 > mx0 {
                      continue
                    }
                    let a0 = arr0[v0 - bk0]
                    if is_map0 {
                      if a0 < 0 {
                        continue
                      }
                    } else if a0 <= 0 {
                      continue
                    }
                    let bkv = kd[r]
                    if bkv < act_min {
                      act_min = bkv
                    }
                    if bkv > act_max {
                      act_max = bkv
                    }
                    let d = bkv - zmin
                    let nm = dir_mult[d] + 1
                    dir_mult[d] = nm
                    if nm > max_mult {
                      max_mult = nm
                    }
                    any = true
                    built_cnt += 1
                  }
                }
                base += 64
              }
            } else {
              let blk_sel = FixedArray::make(64, 0)
              let cr = if nsteps == 1 && !fast_st1 {
                FixedArray::make(leaves.length(), -1)
              } else {
                []
              }
              let mut base = s0 >> 6 << 6
              while base < e0 {
                let cnt = fill_blk_sel(
                  dleaf, kh, base, s0, e0, blk_sel, catalog, stats,
                )
                for i in 0..<cnt {
                  let r = blk_sel[i]
                  if fast_st1 {
                    let v0 = kd0[r]
                    if v0 < mn0 || v0 > mx0 {
                      continue
                    }
                    let a0 = arr0[v0 - bk0]
                    if is_map0 {
                      if a0 < 0 {
                        continue
                      }
                    } else if a0 <= 0 {
                      continue
                    }
                    let bkv = kd[r]
                    if bkv < act_min {
                      act_min = bkv
                    }
                    if bkv > act_max {
                      act_max = bkv
                    }
                    let d = bkv - zmin
                    let nm = dir_mult[d] + 1
                    dir_mult[d] = nm
                    if nm > max_mult {
                      max_mult = nm
                    }
                    any = true
                    built_cnt += 1
                  } else if nsteps == 1 {
                    cr[dleaf.leaf_id] = r
                    let r0 = cr[kl0]
                    if r0 < 0 || (kn0 && !@types.bitmap_is_valid(kv0, r0)) {
                      continue
                    }
                    let v0 = kd0[r0]
                    if v0 < mn0 || v0 > mx0 {
                      continue
                    }
                    let a0 = arr0[v0 - bk0]
                    if is_map0 {
                      if a0 < 0 {
                        continue
                      }
                      cr[lv0] = a0
                    } else if a0 <= 0 {
                      continue
                    }
                    let kr_b = cr[b_key_leaf]
                    if kr_b < 0 || (kn && !@types.bitmap_is_valid(kv, kr_b)) {
                      continue
                    }
                    let bkv = kd[kr_b]
                    if bkv < act_min {
                      act_min = bkv
                    }
                    if bkv > act_max {
                      act_max = bkv
                    }
                    let d = bkv - zmin
                    let nm = dir_mult[d] + 1
                    dir_mult[d] = nm
                    if nm > max_mult {
                      max_mult = nm
                    }
                    any = true
                    built_cnt += 1
                  } else if !kn || @types.bitmap_is_valid(kv, r) {
                    let bkv = kd[r]
                    if bkv < act_min {
                      act_min = bkv
                    }
                    if bkv > act_max {
                      act_max = bkv
                    }
                    let d = bkv - zmin
                    let nm = dir_mult[d] + 1
                    dir_mult[d] = nm
                    if nm > max_mult {
                      max_mult = nm
                    }
                    any = true
                    built_cnt += 1
                  }
                }
                base += 64
              }
            }
            if !any {
              return Some(EmptyLookup)
            }
            stats.hash_builds += 1
            stats.logical_hash_builds += built_cnt
            return Some(
              DirFilter(
                base_k=zmin,
                min_k=act_min,
                max_k=act_max,
                max_mult~,
                dir_mult~,
              ),
            )
          } else {
            let dir_row = FixedArray::make(zspan + 1, -1)
            let mut act_min = 0x7fffffff
            let mut act_max = -0x7fffffff - 1
            let mut any = false
            let mut built_cnt = 0
            let mut has_dup = false
            let live_is_d = live_lid == dleaf.leaf_id
            if nsteps == 0 && d_no_preds && kh is None && !kn {
              stats.rows_scanned += ((e0 - 1) >> 6) - (s0 >> 6) + 1
              stats.logical_rows_scanned += e0 - s0
              for r in s0..<e0 {
                let bkv = kd[r]
                let d = bkv - zmin
                if dir_row[d] >= 0 {
                  has_dup = true
                  break
                }
                dir_row[d] = r
                if bkv < act_min {
                  act_min = bkv
                }
                if bkv > act_max {
                  act_max = bkv
                }
                any = true
                built_cnt += 1
              }
            } else if single_pred_tag != 0 {
              let bp0 = dleaf.preds[0]
              let mut base = s0 >> 6 << 6
              while base < e0 && !has_dup {
                let z = check_bound_pred_synopsis(bp0, syns, base >> 6)
                if z >= 0 {
                  stats.rows_scanned += 1
                  let b_lo = if s0 > base { s0 } else { base }
                  let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
                  stats.logical_rows_scanned += b_hi - b_lo
                  match bp0 {
                    BPStrEq(dict_ids=pdi, dict_id=pdid, ..) =>
                      for r in b_lo..<b_hi {
                        if z > 0 || pdi[r] == pdid {
                          let bkv = kd[r]
                          let d = bkv - zmin
                          if dir_row[d] >= 0 {
                            has_dup = true
                            break
                          }
                          dir_row[d] = r
                          if bkv < act_min {
                            act_min = bkv
                          }
                          if bkv > act_max {
                            act_max = bkv
                          }
                          any = true
                          built_cnt += 1
                        }
                      }
                    BPIntConst(data=pda, op=pop, rhs=prhs, ..) =>
                      for r in b_lo..<b_hi {
                        if z > 0 || eval_int_cmp(pop, pda[r], prhs) {
                          let bkv = kd[r]
                          let d = bkv - zmin
                          if dir_row[d] >= 0 {
                            has_dup = true
                            break
                          }
                          dir_row[d] = r
                          if bkv < act_min {
                            act_min = bkv
                          }
                          if bkv > act_max {
                            act_max = bkv
                          }
                          any = true
                          built_cnt += 1
                        }
                      }
                    BPFloatConst(data=pda, op=pop, rhs=prhs, ..) =>
                      for r in b_lo..<b_hi {
                        if z > 0 || eval_float_cmp(pop, pda[r], prhs) {
                          let bkv = kd[r]
                          let d = bkv - zmin
                          if dir_row[d] >= 0 {
                            has_dup = true
                            break
                          }
                          dir_row[d] = r
                          if bkv < act_min {
                            act_min = bkv
                          }
                          if bkv > act_max {
                            act_max = bkv
                          }
                          any = true
                          built_cnt += 1
                        }
                      }
                    _ => ()
                  }
                }
                base += 64
              }
            } else if fast_st1 && d_no_preds {
              let mut base = s0 >> 6 << 6
              while base < e0 && !has_dup {
                if check_word_kr_bound(kh, syns, base >> 6) {
                  stats.rows_scanned += 1
                  let b_lo = if s0 > base { s0 } else { base }
                  let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
                  stats.logical_rows_scanned += b_hi - b_lo
                  for r in b_lo..<b_hi {
                    let v0 = kd0[r]
                    if v0 < mn0 || v0 > mx0 {
                      continue
                    }
                    let a0 = arr0[v0 - bk0]
                    if is_map0 {
                      if a0 < 0 {
                        continue
                      }
                    } else if a0 <= 0 {
                      continue
                    }
                    let bkv = kd[r]
                    let d = bkv - zmin
                    if dir_row[d] >= 0 {
                      has_dup = true
                      break
                    }
                    dir_row[d] = if live_is_d { r } else { a0 }
                    if bkv < act_min {
                      act_min = bkv
                    }
                    if bkv > act_max {
                      act_max = bkv
                    }
                    any = true
                    built_cnt += 1
                  }
                }
                base += 64
              }
            } else {
              let blk_sel = FixedArray::make(64, 0)
              let cr = if nsteps == 1 && !fast_st1 {
                FixedArray::make(leaves.length(), -1)
              } else {
                []
              }
              let mut base = s0 >> 6 << 6
              while base < e0 && !has_dup {
                let cnt = fill_blk_sel(
                  dleaf, kh, base, s0, e0, blk_sel, catalog, stats,
                )
                for i in 0..<cnt {
                  let r = blk_sel[i]
                  if fast_st1 {
                    let v0 = kd0[r]
                    if v0 < mn0 || v0 > mx0 {
                      continue
                    }
                    let a0 = arr0[v0 - bk0]
                    if is_map0 {
                      if a0 < 0 {
                        continue
                      }
                    } else if a0 <= 0 {
                      continue
                    }
                    let bkv = kd[r]
                    let d = bkv - zmin
                    if dir_row[d] >= 0 {
                      has_dup = true
                      break
                    }
                    dir_row[d] = if live_is_d { r } else { a0 }
                    if bkv < act_min {
                      act_min = bkv
                    }
                    if bkv > act_max {
                      act_max = bkv
                    }
                    any = true
                    built_cnt += 1
                  } else if nsteps == 1 {
                    cr[dleaf.leaf_id] = r
                    let r0 = cr[kl0]
                    if r0 < 0 || (kn0 && !@types.bitmap_is_valid(kv0, r0)) {
                      continue
                    }
                    let v0 = kd0[r0]
                    if v0 < mn0 || v0 > mx0 {
                      continue
                    }
                    let a0 = arr0[v0 - bk0]
                    if is_map0 {
                      if a0 < 0 {
                        continue
                      }
                      cr[lv0] = a0
                    } else if a0 <= 0 {
                      continue
                    }
                    let kr_b = cr[b_key_leaf]
                    if kr_b < 0 || (kn && !@types.bitmap_is_valid(kv, kr_b)) {
                      continue
                    }
                    let bkv = kd[kr_b]
                    let d = bkv - zmin
                    if dir_row[d] >= 0 {
                      has_dup = true
                      break
                    }
                    dir_row[d] = cr[live_lid]
                    if bkv < act_min {
                      act_min = bkv
                    }
                    if bkv > act_max {
                      act_max = bkv
                    }
                    any = true
                    built_cnt += 1
                  } else if !kn || @types.bitmap_is_valid(kv, r) {
                    let bkv = kd[r]
                    let d = bkv - zmin
                    if dir_row[d] >= 0 {
                      has_dup = true
                      break
                    }
                    dir_row[d] = r
                    if bkv < act_min {
                      act_min = bkv
                    }
                    if bkv > act_max {
                      act_max = bkv
                    }
                    any = true
                    built_cnt += 1
                  }
                }
                base += 64
              }
            }
            if !has_dup {
              if !any {
                return Some(EmptyLookup)
              }
              stats.hash_builds += 1
              stats.logical_hash_builds += built_cnt
              return Some(
                DirMap1(
                  base_k=zmin,
                  min_k=act_min,
                  max_k=act_max,
                  live_leaf=live_lid,
                  dir_row~,
                ),
              )
            }
          }
        }
      }
    }
  }

  let col = HBuildCollector::new(b_key_leaf, kd, kv, kn, live_fa, e0 - s0)
  let build_cr = FixedArray::make(leaves.length(), -1)
  let blk_sel = FixedArray::make(64, 0)
  let mut base = s0 >> 6 << 6
  while base < e0 {
    let cnt = fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
    for i in 0..<cnt {
      build_cr[dleaf.leaf_id] = blk_sel[i]
      if nsteps == 0 {
        col.push(build_cr)
      } else {
        stats.logical_hash_probes += nsteps
        exec_steps_for_build(0, steps, build_cr, col, catalog, stats)
      }
    }
    base += 64
  }
  flush_linear_csr_stats(steps, stats)
  match col.finalize() {
    Some(lk) => {
      if !(lk is EmptyLookup) {
        stats.hash_builds += 1
        stats.logical_hash_builds += col.count
      }
      Some(lk)
    }
    None => None
  }
}

///|
fn exec_steps_for_sink(
  si : Int32,
  steps : Array[HLinearStep],
  cur_rows : FixedArray[Int32],
  sink : HolisticAggSink,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Unit raise @types.SqlOptError {
  if si >= steps.length() {
    sink.push_tuple(cur_rows)
    return
  }
  let step = steps[si]
  if step.is_strict_1to1() {
    if eval_1to1_step(step, cur_rows, catalog, stats) {
      exec_steps_for_sink(si + 1, steps, cur_rows, sink, catalog, stats)
    }
    return
  }
  match step {
    LProbePK(
      is_left_join=true,
      key_leaf~,
      key_data~,
      key_valid~,
      key_nulls~,
      pk_leaf~,
      min_key~,
      max_key~,
      is_dense_id~,
      row_of_key~,
      right_all_leaves~,
    ) => {
      let kr = cur_rows[key_leaf]
      let mut pr = -1
      if kr >= 0 && (!key_nulls || @types.bitmap_is_valid(key_valid, kr)) {
        let kv = key_data[kr]
        if kv >= min_key && kv <= max_key {
          let off = if min_key >= -1000000000 && max_key <= 1000000000 {
            @verified.direct_hash_offset_safe(kv, min_key, max_key)
          } else {
            kv - min_key
          }
          let cand = if is_dense_id { off } else { row_of_key[off] }
          if cand >= pk_leaf.s0 &&
            cand < pk_leaf.e0 &&
            (
              pk_leaf.preds.is_empty() ||
              eval_bound_preds_row(pk_leaf, cand, catalog, stats)
            ) {
            pr = cand
          }
        }
      }
      if pr >= 0 {
        cur_rows[pk_leaf.leaf_id] = pr
      } else {
        for rl in right_all_leaves {
          cur_rows[rl] = -1
        }
      }
      exec_steps_for_sink(si + 1, steps, cur_rows, sink, catalog, stats)
    }
    LProbeCSR(key_leaf~, key_data~, key_valid~, key_nulls~, csr_leaf~, csr~, ..) as cn => {
      if csr_leaf.always_false || csr_leaf.s0 >= csr_leaf.e0 {
        return
      }
      let kr = cur_rows[key_leaf]
      if kr < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, kr)) {
        return
      }
      let kv = key_data[kr]
      if kv < csr.min_key || kv > csr.max_key {
        return
      }
      let kd = kv - csr.min_key
      let mut r_lo = csr.offsets[kd]
      let mut r_hi = csr.offsets[kd + 1]
      if r_lo < csr_leaf.s0 {
        r_lo = csr_leaf.s0
      }
      if r_hi > csr_leaf.e0 {
        r_hi = csr_leaf.e0
      }
      if r_lo >= r_hi {
        return
      }
      cn.touched_runs += 1
      let no_p = csr_leaf.preds.is_empty()
      for r in r_lo..<r_hi {
        if no_p || eval_bound_preds_row(csr_leaf, r, catalog, stats) {
          cur_rows[csr_leaf.leaf_id] = r
          exec_steps_for_sink(si + 1, steps, cur_rows, sink, catalog, stats)
          if sink.stopped {
            return
          }
        }
      }
    }
    LProbeUnclusteredCSR(
      is_left_join~,
      key_leaf~,
      key_data~,
      key_valid~,
      key_nulls~,
      u_leaf~,
      ucsr~,
      right_all_leaves~,
      ..
    ) as un => {
      let kr = cur_rows[key_leaf]
      let mut emitted = false
      if !u_leaf.always_false &&
        u_leaf.s0 < u_leaf.e0 &&
        kr >= 0 &&
        (!key_nulls || @types.bitmap_is_valid(key_valid, kr)) {
        let kv = key_data[kr]
        let min_u = ucsr.min_key.reinterpret_as_uint()
        let span_u = ucsr.max_key.reinterpret_as_uint() - min_u
        let d_u = kv.reinterpret_as_uint() - min_u
        if d_u <= span_u {
          let d = d_u.reinterpret_as_int()
          let p_lo = ucsr.offsets[d]
          let p_hi = ucsr.offsets[d + 1]
          if p_lo < p_hi {
            un.touched_runs += 1
            let rids = ucsr.row_ids
            let s0 = u_leaf.s0
            let e0 = u_leaf.e0
            let no_p = u_leaf.preds.is_empty()
            for p in p_lo..<p_hi {
              let ur = rids[p]
              if ur >= e0 {
                break
              }
              if ur >= s0 &&
                (no_p || eval_bound_preds_row(u_leaf, ur, catalog, stats)) {
                emitted = true
                cur_rows[u_leaf.leaf_id] = ur
                exec_steps_for_sink(
                  si + 1,
                  steps,
                  cur_rows,
                  sink,
                  catalog,
                  stats,
                )
                if sink.stopped {
                  return
                }
              }
            }
          }
        }
      }
      if is_left_join && !emitted {
        for rl in right_all_leaves {
          cur_rows[rl] = -1
        }
        exec_steps_for_sink(si + 1, steps, cur_rows, sink, catalog, stats)
      }
    }
    LHashLookup(
      is_left_join~,
      key_leaf~,
      key_data~,
      key_valid~,
      key_nulls~,
      lookup~,
      right_all_leaves~,
    ) => {
      let kr = cur_rows[key_leaf]
      let ok = kr >= 0 && (!key_nulls || @types.bitmap_is_valid(key_valid, kr))
      let kv = if ok { key_data[kr] } else { 0 }
      match lookup {
        EmptyLookup =>
          if is_left_join {
            for rl in right_all_leaves {
              cur_rows[rl] = -1
            }
            exec_steps_for_sink(si + 1, steps, cur_rows, sink, catalog, stats)
          }
        DirFilter(base_k~, min_k~, max_k~, dir_mult~, ..) => {
          let mult = if ok && kv >= min_k && kv <= max_k {
            dir_mult[kv - base_k]
          } else {
            0
          }
          if mult > 0 {
            if is_left_join {
              for rl in right_all_leaves {
                cur_rows[rl] = 0
              }
            }
            for _ in 0..<mult {
              exec_steps_for_sink(si + 1, steps, cur_rows, sink, catalog, stats)
              if sink.stopped {
                return
              }
            }
          } else if is_left_join {
            for rl in right_all_leaves {
              cur_rows[rl] = -1
            }
            exec_steps_for_sink(si + 1, steps, cur_rows, sink, catalog, stats)
          }
        }
        DirMap1(base_k~, min_k~, max_k~, live_leaf~, dir_row~) => {
          let br = if ok && kv >= min_k && kv <= max_k {
            dir_row[kv - base_k]
          } else {
            -1
          }
          if br >= 0 {
            cur_rows[live_leaf] = br
            exec_steps_for_sink(si + 1, steps, cur_rows, sink, catalog, stats)
          } else if is_left_join {
            for rl in right_all_leaves {
              cur_rows[rl] = -1
            }
            exec_steps_for_sink(si + 1, steps, cur_rows, sink, catalog, stats)
          }
        }
        DirChain(
          base_k~,
          min_k~,
          max_k~,
          live_leaves~,
          dir_head~,
          next_eid~,
          entry_rows~,
        ) => {
          let mut eid = if ok && kv >= min_k && kv <= max_k {
            dir_head[kv - base_k]
          } else {
            -1
          }
          if eid >= 0 {
            let m = live_leaves.length()
            while eid >= 0 {
              let base_off = eid * m
              for j in 0..<m {
                cur_rows[live_leaves[j]] = entry_rows[base_off + j]
              }
              exec_steps_for_sink(si + 1, steps, cur_rows, sink, catalog, stats)
              if sink.stopped {
                return
              }
              eid = @verified.hash_chain_step_terminates(
                eid,
                next_eid,
                next_eid.length(),
              )
            }
          } else if is_left_join {
            for rl in right_all_leaves {
              cur_rows[rl] = -1
            }
            exec_steps_for_sink(si + 1, steps, cur_rows, sink, catalog, stats)
          }
        }
      }
    }
    _ => ()
  }
}

///|
fn exec_1step_dir_into_sink(
  dleaf : HLeafBound,
  kr_opt : HKeyRangeFilter?,
  kl : Int32,
  kd : FixedArray[Int32],
  kv : FixedArray[UInt64],
  kn : Bool,
  base_k : Int32,
  min_k : Int32,
  max_k : Int32,
  tag : Int32,
  dir_arr : FixedArray[Int32],
  live_leaf : Int32,
  kbits : FixedArray[UInt64],
  cur_rows : FixedArray[Int32],
  sink : HolisticAggSink,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Unit raise @types.SqlOptError {
  let (s0, e0) = tighten_bounds_by_kr(dleaf, kr_opt)
  if s0 >= e0 {
    return
  }
  let d_lid = dleaf.leaf_id
  let syns = dleaf.ct.synopses
  let nfp = dleaf.preds.length()
  let d_pred_tag = if nfp == 0 {
    0
  } else if nfp == 1 {
    match dleaf.preds[0] {
      BPIntConst(has_nulls=false, ..) => 1
      BPFloatConst(has_nulls=false, ..) => 2
      BPStrEq(has_nulls=false, ..) => 3
      _ => 4
    }
  } else {
    4
  }
  let blk_sel : FixedArray[Int32] = if d_pred_tag == 4 {
    FixedArray::make(64, 0)
  } else {
    []
  }
  let dd_pair : (Int32, FixedArray[Int32])? = match sink.gmode {
    GStrDictDirect(leaf_id=gl, dict_ids=gdi, needs_seen=false, ..) =>
      Some((gl, gdi))
    _ => None
  }
  let fast_k = kl == d_lid && !kn
  let mut p_int_data : FixedArray[Int32] = []
  let mut p_int_op : @sql.BinOp = Eq
  let mut p_int_rhs = 0
  let mut p_flt_data : FixedArray[Double] = []
  let mut p_flt_op : @sql.BinOp = Eq
  let mut p_flt_rhs = 0.0
  let mut p_str_dids : FixedArray[Int32] = []
  let mut p_str_did = 0
  if d_pred_tag == 1 {
    match dleaf.preds[0] {
      BPIntConst(data~, op~, rhs~, ..) => {
        p_int_data = data
        p_int_op = op
        p_int_rhs = rhs
      }
      _ => ()
    }
  } else if d_pred_tag == 2 {
    match dleaf.preds[0] {
      BPFloatConst(data~, op~, rhs~, ..) => {
        p_flt_data = data
        p_flt_op = op
        p_flt_rhs = rhs
      }
      _ => ()
    }
  } else if d_pred_tag == 3 {
    match dleaf.preds[0] {
      BPStrEq(dict_ids~, dict_id~, ..) => {
        p_str_dids = dict_ids
        p_str_did = dict_id
      }
      _ => ()
    }
  }
  let bits0 = if kbits.length() == 1 { kbits[0] } else { 0UL }
  let one_word_bits = kbits.length() == 1
  let mut step_probed = 0
  let mut base = s0 >> 6 << 6
  while base < e0 && !sink.stopped {
    let mut all_pass = false
    let cnt = if d_pred_tag == 4 {
      fill_blk_sel(dleaf, kr_opt, base, s0, e0, blk_sel, catalog, stats)
    } else {
      let w = base >> 6
      if !check_word_kr_bound(kr_opt, syns, w) {
        base += 64
        continue
      }
      if d_pred_tag == 0 {
        all_pass = true
      } else {
        let z = check_bound_pred_synopsis(dleaf.preds[0], syns, w)
        if z < 0 {
          base += 64
          continue
        }
        all_pass = z > 0
      }
      stats.rows_scanned += 1
      stats.logical_rows_scanned += (if e0 < base + 64 {
          e0
        } else {
          base + 64
        }) -
        (if s0 > base { s0 } else { base })
      -1
    }
    let b_lo = if s0 > base { s0 } else { base }
    let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
    let iter_n = if d_pred_tag == 4 { cnt } else { b_hi - b_lo }
    for i in 0..<iter_n {
      let dr = if d_pred_tag == 4 { blk_sel[i] } else { b_lo + i }
      if d_pred_tag != 4 && !all_pass {
        let ok_p = if d_pred_tag == 1 {
          eval_int_cmp(p_int_op, p_int_data[dr], p_int_rhs)
        } else if d_pred_tag == 2 {
          eval_float_cmp(p_flt_op, p_flt_data[dr], p_flt_rhs)
        } else {
          p_str_dids[dr] == p_str_did
        }
        if !ok_p {
          continue
        }
      }
      step_probed += 1
      if fast_k {
        let key_v = kd[dr]
        if tag == 0 {
          if key_v >= min_k && key_v <= max_k && dir_arr[key_v - base_k] > 0 {
            cur_rows[d_lid] = dr
            match dd_pair {
              Some((gl, gdi)) =>
                sink.update_aggs_at_gid(gdi[cur_rows[gl]], cur_rows)
              None => sink.push_tuple(cur_rows)
            }
          }
        } else if tag == 1 {
          if key_v >= min_k && key_v <= max_k {
            let br = dir_arr[key_v - base_k]
            if br >= 0 {
              cur_rows[d_lid] = dr
              cur_rows[live_leaf] = br
              match dd_pair {
                Some((gl, gdi)) =>
                  sink.update_aggs_at_gid(gdi[cur_rows[gl]], cur_rows)
                None => sink.push_tuple(cur_rows)
              }
            }
          }
        } else {
          let hit = key_v >= min_k &&
            key_v <= max_k &&
            ({
              let d = key_v - base_k
              if one_word_bits {
                ((bits0 >> (d & 63)) & 1UL) != 0UL
              } else {
                ((kbits[d >> 6] >> (d & 63)) & 1UL) != 0UL
              }
            })
          if (tag == 2 && hit) || (tag == 3 && !hit) {
            cur_rows[d_lid] = dr
            match dd_pair {
              Some((gl, gdi)) =>
                sink.update_aggs_at_gid(gdi[cur_rows[gl]], cur_rows)
              None => sink.push_tuple(cur_rows)
            }
          }
        }
      } else {
        cur_rows[d_lid] = dr
        let kr = cur_rows[kl]
        if kr < 0 || (kn && !@types.bitmap_is_valid(kv, kr)) {
          if tag == 3 {
            match dd_pair {
              Some((gl, gdi)) =>
                sink.update_aggs_at_gid(gdi[cur_rows[gl]], cur_rows)
              None => sink.push_tuple(cur_rows)
            }
          }
          continue
        }
        let key_v = kd[kr]
        if tag == 0 {
          if key_v >= min_k && key_v <= max_k && dir_arr[key_v - base_k] > 0 {
            match dd_pair {
              Some((gl, gdi)) =>
                sink.update_aggs_at_gid(gdi[cur_rows[gl]], cur_rows)
              None => sink.push_tuple(cur_rows)
            }
          }
        } else if tag == 1 {
          if key_v >= min_k && key_v <= max_k {
            let br = dir_arr[key_v - base_k]
            if br >= 0 {
              cur_rows[live_leaf] = br
              match dd_pair {
                Some((gl, gdi)) =>
                  sink.update_aggs_at_gid(gdi[cur_rows[gl]], cur_rows)
                None => sink.push_tuple(cur_rows)
              }
            }
          }
        } else {
          let hit = key_v >= min_k &&
            key_v <= max_k &&
            ({
              let d = key_v - base_k
              if one_word_bits {
                ((bits0 >> (d & 63)) & 1UL) != 0UL
              } else {
                ((kbits[d >> 6] >> (d & 63)) & 1UL) != 0UL
              }
            })
          if (tag == 2 && hit) || (tag == 3 && !hit) {
            match dd_pair {
              Some((gl, gdi)) =>
                sink.update_aggs_at_gid(gdi[cur_rows[gl]], cur_rows)
              None => sink.push_tuple(cur_rows)
            }
          }
        }
      }
      if sink.stopped {
        break
      }
    }
    base += 64
  }
  if step_probed > 0 {
    stats.hash_probes += @types.valid_word_count(step_probed)
    stats.logical_hash_probes += step_probed
  }
}

///|
fn exec_1step_semi_offsets_into_sink(
  dleaf : HLeafBound,
  kh : HKeyRangeFilter?,
  is_anti : Bool,
  key_leaf : Int32,
  key_data : FixedArray[Int32],
  key_valid : FixedArray[UInt64],
  key_nulls : Bool,
  min_key : Int32,
  max_key : Int32,
  offsets : FixedArray[Int32],
  cur_rows : FixedArray[Int32],
  sink : HolisticAggSink,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Unit raise @types.SqlOptError {
  let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
  if s0 >= e0 {
    return
  }
  let d_lid = dleaf.leaf_id
  let syns = dleaf.ct.synopses
  let nfp = dleaf.preds.length()
  let d_pred_tag = if nfp == 0 {
    0
  } else if nfp == 1 {
    match dleaf.preds[0] {
      BPIntConst(has_nulls=false, ..) => 1
      BPFloatConst(has_nulls=false, ..) => 2
      BPStrEq(has_nulls=false, ..) => 3
      _ => 4
    }
  } else {
    4
  }
  let blk_sel : FixedArray[Int32] = if d_pred_tag == 4 {
    FixedArray::make(64, 0)
  } else {
    []
  }
  let mut p_int_data : FixedArray[Int32] = []
  let mut p_int_op : @sql.BinOp = Eq
  let mut p_int_rhs = 0
  let mut p_flt_data : FixedArray[Double] = []
  let mut p_flt_op : @sql.BinOp = Eq
  let mut p_flt_rhs = 0.0
  let mut p_str_dids : FixedArray[Int32] = []
  let mut p_str_did = 0
  if d_pred_tag == 1 {
    match dleaf.preds[0] {
      BPIntConst(data~, op~, rhs~, ..) => {
        p_int_data = data
        p_int_op = op
        p_int_rhs = rhs
      }
      _ => ()
    }
  } else if d_pred_tag == 2 {
    match dleaf.preds[0] {
      BPFloatConst(data~, op~, rhs~, ..) => {
        p_flt_data = data
        p_flt_op = op
        p_flt_rhs = rhs
      }
      _ => ()
    }
  } else if d_pred_tag == 3 {
    match dleaf.preds[0] {
      BPStrEq(dict_ids~, dict_id~, ..) => {
        p_str_dids = dict_ids
        p_str_did = dict_id
      }
      _ => ()
    }
  }
  let fast_k = key_leaf == d_lid && !key_nulls
  let dd_pair : (Int32, FixedArray[Int32])? = match sink.gmode {
    GStrDictDirect(leaf_id=gl, dict_ids=gdi, needs_seen=false, ..) =>
      Some((gl, gdi))
    _ => None
  }
  let fast_sum : FixedArray[Double]? = if sink.aggs.length() == 2 &&
    sink.aggs[0] is HACountStar {
    match sink.aggs[1] {
      HASum(
        fe=HFloatCol(leaf_id=fl, data=fdata, has_nulls=false, ..),
        nonnull=true,
        ..
      ) if fl == d_lid => Some(fdata)
      HAAvg(
        fe=HFloatCol(leaf_id=fl, data=fdata, has_nulls=false, ..),
        nonnull=true,
      ) if fl == d_lid => Some(fdata)
      _ => None
    }
  } else {
    None
  }
  let mut step_probed = 0
  let mut touched = 0
  let mut base = s0 >> 6 << 6
  while base < e0 && !sink.stopped {
    let mut all_pass = false
    let cnt = if d_pred_tag == 4 {
      fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
    } else {
      let w = base >> 6
      if !check_word_kr_bound(kh, syns, w) {
        base += 64
        continue
      }
      if d_pred_tag == 0 {
        all_pass = true
      } else {
        let z = check_bound_pred_synopsis(dleaf.preds[0], syns, w)
        if z < 0 {
          base += 64
          continue
        }
        all_pass = z > 0
      }
      stats.rows_scanned += 1
      stats.logical_rows_scanned += (if e0 < base + 64 {
          e0
        } else {
          base + 64
        }) -
        (if s0 > base { s0 } else { base })
      -1
    }
    let b_lo = if s0 > base { s0 } else { base }
    let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
    let iter_n = if d_pred_tag == 4 { cnt } else { b_hi - b_lo }
    for i in 0..<iter_n {
      let dr = if d_pred_tag == 4 { blk_sel[i] } else { b_lo + i }
      if d_pred_tag != 4 && !all_pass {
        let ok_p = if d_pred_tag == 1 {
          eval_int_cmp(p_int_op, p_int_data[dr], p_int_rhs)
        } else if d_pred_tag == 2 {
          eval_float_cmp(p_flt_op, p_flt_data[dr], p_flt_rhs)
        } else {
          p_str_dids[dr] == p_str_did
        }
        if !ok_p {
          continue
        }
      }
      step_probed += 1
      cur_rows[d_lid] = dr
      let kr = if fast_k { dr } else { cur_rows[key_leaf] }
      let mut matched = false
      if kr >= 0 && (!key_nulls || @types.bitmap_is_valid(key_valid, kr)) {
        let kv = key_data[kr]
        if kv >= min_key && kv <= max_key {
          let kd = kv - min_key
          touched += 1
          matched = offsets[kd + 1] > offsets[kd]
        }
      }
      if matched != is_anti {
        match (fast_sum, dd_pair) {
          (Some(fdata), Some((gl, gdi))) => {
            let gid = gdi[cur_rows[gl]]
            sink.cnt0[gid] += 1
            sink.sum1[gid] += fdata[dr]
            sink.cnt1[gid] += 1
          }
          (_, Some((gl, gdi))) =>
            sink.update_aggs_at_gid(gdi[cur_rows[gl]], cur_rows)
          (_, None) => sink.push_tuple(cur_rows)
        }
        if sink.stopped {
          break
        }
      }
    }
    base += 64
  }
  if step_probed > 0 {
    stats.logical_hash_probes += step_probed
  }
  if touched > 0 {
    stats.rows_scanned += @types.valid_word_count(touched)
    stats.logical_rows_scanned += touched
  }
}

///|
fn exec_1step_semi_ucsr_into_sink(
  dleaf : HLeafBound,
  kh : HKeyRangeFilter?,
  is_anti : Bool,
  key_leaf : Int32,
  key_data : FixedArray[Int32],
  key_valid : FixedArray[UInt64],
  key_nulls : Bool,
  u_leaf : HLeafBound,
  ucsr : @types.UnclusteredCSR,
  col_cmp : (FixedArray[Int32], @sql.BinOp, FixedArray[Int32])?,
  cur_rows : FixedArray[Int32],
  sink : HolisticAggSink,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Unit raise @types.SqlOptError {
  let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
  if s0 >= e0 {
    return
  }
  let d_lid = dleaf.leaf_id
  let syns = dleaf.ct.synopses
  let nfp = dleaf.preds.length()
  let d_pred_tag = if nfp == 0 {
    0
  } else if nfp == 1 {
    match dleaf.preds[0] {
      BPIntConst(has_nulls=false, ..) => 1
      BPFloatConst(has_nulls=false, ..) => 2
      BPStrEq(has_nulls=false, ..) => 3
      _ => 4
    }
  } else {
    4
  }
  let blk_sel : FixedArray[Int32] = if d_pred_tag == 4 {
    FixedArray::make(64, 0)
  } else {
    []
  }
  let mut p_int_data : FixedArray[Int32] = []
  let mut p_int_op : @sql.BinOp = Eq
  let mut p_int_rhs = 0
  let mut p_flt_data : FixedArray[Double] = []
  let mut p_flt_op : @sql.BinOp = Eq
  let mut p_flt_rhs = 0.0
  let mut p_str_dids : FixedArray[Int32] = []
  let mut p_str_did = 0
  if d_pred_tag == 1 {
    match dleaf.preds[0] {
      BPIntConst(data~, op~, rhs~, ..) => {
        p_int_data = data
        p_int_op = op
        p_int_rhs = rhs
      }
      _ => ()
    }
  } else if d_pred_tag == 2 {
    match dleaf.preds[0] {
      BPFloatConst(data~, op~, rhs~, ..) => {
        p_flt_data = data
        p_flt_op = op
        p_flt_rhs = rhs
      }
      _ => ()
    }
  } else if d_pred_tag == 3 {
    match dleaf.preds[0] {
      BPStrEq(dict_ids~, dict_id~, ..) => {
        p_str_dids = dict_ids
        p_str_did = dict_id
      }
      _ => ()
    }
  }
  let u_np = u_leaf.preds.length()
  let u_tag = if u_np == 0 {
    0
  } else if u_np == 1 {
    match u_leaf.preds[0] {
      BPIntConst(has_nulls=false, ..) => 1
      BPStrEq(has_nulls=false, ..) => 2
      BPFloatConst(has_nulls=false, ..) => 3
      _ => 4
    }
  } else {
    4
  }
  let mut u_idata : FixedArray[Int32] = []
  let mut u_iop : @sql.BinOp = Eq
  let mut u_irhs = 0
  let mut u_sdata : FixedArray[Int32] = []
  let mut u_sdid = 0
  let mut u_fdata : FixedArray[Double] = []
  let mut u_fop : @sql.BinOp = Eq
  let mut u_frhs = 0.0
  if u_tag == 1 {
    match u_leaf.preds[0] {
      BPIntConst(data~, op~, rhs~, ..) => {
        u_idata = data
        u_iop = op
        u_irhs = rhs
      }
      _ => ()
    }
  } else if u_tag == 2 {
    match u_leaf.preds[0] {
      BPStrEq(dict_ids~, dict_id~, ..) => {
        u_sdata = dict_ids
        u_sdid = dict_id
      }
      _ => ()
    }
  } else if u_tag == 3 {
    match u_leaf.preds[0] {
      BPFloatConst(data~, op~, rhs~, ..) => {
        u_fdata = data
        u_fop = op
        u_frhs = rhs
      }
      _ => ()
    }
  }
  let mut cop_code = 0
  let mut cop_ldata : FixedArray[Int32] = []
  let mut cop_rdata : FixedArray[Int32] = []
  match col_cmp {
    Some((dl, cop, dr_col)) => {
      cop_ldata = dl
      cop_rdata = dr_col
      cop_code = match cop {
        Gt => 1
        Lt => 2
        Ge => 3
        Le => 4
        Eq => 5
        Ne => 6
        _ => 0
      }
    }
    None => ()
  }
  let fast_k = key_leaf == d_lid && !key_nulls
  let dd_pair : (Int32, FixedArray[Int32])? = match sink.gmode {
    GStrDictDirect(leaf_id=gl, dict_ids=gdi, needs_seen=false, ..) =>
      Some((gl, gdi))
    _ => None
  }
  let fast_sum : FixedArray[Double]? = if sink.aggs.length() == 2 &&
    sink.aggs[0] is HACountStar {
    match sink.aggs[1] {
      HASum(
        fe=HFloatCol(leaf_id=fl, data=fdata, has_nulls=false, ..),
        nonnull=true,
        ..
      ) if fl == d_lid => Some(fdata)
      HAAvg(
        fe=HFloatCol(leaf_id=fl, data=fdata, has_nulls=false, ..),
        nonnull=true,
      ) if fl == d_lid => Some(fdata)
      _ => None
    }
  } else {
    None
  }
  let u_op_code = match u_iop {
    Gt => 1
    Lt => 2
    Ge => 3
    Le => 4
    Eq => 5
    Ne => 6
    _ => 0
  }
  let u_ok = !u_leaf.always_false && u_leaf.s0 < u_leaf.e0
  let u_s0 = u_leaf.s0
  let u_e0 = u_leaf.e0
  let rids = ucsr.row_ids
  let u_off = ucsr.offsets
  let u_min = ucsr.min_key
  let u_max = ucsr.max_key
  let mut step_probed = 0
  let mut touched = 0
  let mut base = s0 >> 6 << 6
  while base < e0 && !sink.stopped {
    let mut all_pass = false
    let cnt = if d_pred_tag == 4 {
      fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
    } else {
      let w = base >> 6
      if !check_word_kr_bound(kh, syns, w) {
        base += 64
        continue
      }
      if d_pred_tag == 0 {
        all_pass = true
      } else {
        let z = check_bound_pred_synopsis(dleaf.preds[0], syns, w)
        if z < 0 {
          base += 64
          continue
        }
        all_pass = z > 0
      }
      stats.rows_scanned += 1
      stats.logical_rows_scanned += (if e0 < base + 64 {
          e0
        } else {
          base + 64
        }) -
        (if s0 > base { s0 } else { base })
      -1
    }
    let b_lo = if s0 > base { s0 } else { base }
    let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
    let iter_n = if d_pred_tag == 4 { cnt } else { b_hi - b_lo }
    for i in 0..<iter_n {
      let dr = if d_pred_tag == 4 { blk_sel[i] } else { b_lo + i }
      if d_pred_tag != 4 && !all_pass {
        let ok_p = if d_pred_tag == 1 {
          eval_int_cmp(p_int_op, p_int_data[dr], p_int_rhs)
        } else if d_pred_tag == 2 {
          eval_float_cmp(p_flt_op, p_flt_data[dr], p_flt_rhs)
        } else {
          p_str_dids[dr] == p_str_did
        }
        if !ok_p {
          continue
        }
      }
      step_probed += 1
      cur_rows[d_lid] = dr
      let kr = if fast_k { dr } else { cur_rows[key_leaf] }
      let mut matched = false
      if u_ok &&
        kr >= 0 &&
        (!key_nulls || @types.bitmap_is_valid(key_valid, kr)) {
        let kv = key_data[kr]
        if kv >= u_min && kv <= u_max {
          let kd = kv - u_min
          let p_lo = u_off[kd]
          let p_hi = u_off[kd + 1]
          if p_lo < p_hi {
            touched += 1
            if u_tag == 0 {
              for pi in p_lo..<p_hi {
                let rr = rids[pi]
                if rr >= u_s0 && rr < u_e0 {
                  matched = true
                  break
                }
              }
            } else if cop_code != 0 {
              for pi in p_lo..<p_hi {
                let rr = rids[pi]
                if rr >= u_s0 && rr < u_e0 {
                  let lv = cop_ldata[rr]
                  let rv = cop_rdata[rr]
                  let pass = if cop_code == 1 {
                    lv > rv
                  } else if cop_code == 2 {
                    lv < rv
                  } else if cop_code == 3 {
                    lv >= rv
                  } else if cop_code == 4 {
                    lv <= rv
                  } else if cop_code == 5 {
                    lv == rv
                  } else {
                    lv != rv
                  }
                  if pass {
                    matched = true
                    break
                  }
                }
              }
            } else if u_tag == 1 {
              if u_op_code != 0 {
                for pi in p_lo..<p_hi {
                  let rr = rids[pi]
                  if rr >= u_s0 && rr < u_e0 {
                    let uv = u_idata[rr]
                    let pass = if u_op_code == 1 {
                      uv > u_irhs
                    } else if u_op_code == 2 {
                      uv < u_irhs
                    } else if u_op_code == 3 {
                      uv >= u_irhs
                    } else if u_op_code == 4 {
                      uv <= u_irhs
                    } else if u_op_code == 5 {
                      uv == u_irhs
                    } else {
                      uv != u_irhs
                    }
                    if pass {
                      matched = true
                      break
                    }
                  }
                }
              } else {
                for pi in p_lo..<p_hi {
                  let rr = rids[pi]
                  if rr >= u_s0 &&
                    rr < u_e0 &&
                    eval_int_cmp(u_iop, u_idata[rr], u_irhs) {
                    matched = true
                    break
                  }
                }
              }
            } else if u_tag == 2 {
              for pi in p_lo..<p_hi {
                let rr = rids[pi]
                if rr >= u_s0 && rr < u_e0 && u_sdata[rr] == u_sdid {
                  matched = true
                  break
                }
              }
            } else if u_tag == 3 {
              for pi in p_lo..<p_hi {
                let rr = rids[pi]
                if rr >= u_s0 &&
                  rr < u_e0 &&
                  eval_float_cmp(u_fop, u_fdata[rr], u_frhs) {
                  matched = true
                  break
                }
              }
            } else {
              for pi in p_lo..<p_hi {
                let rr = rids[pi]
                if rr >= u_s0 &&
                  rr < u_e0 &&
                  eval_bound_preds_row(u_leaf, rr, catalog, stats) {
                  matched = true
                  break
                }
              }
            }
          }
        }
      }
      if matched != is_anti {
        match (fast_sum, dd_pair) {
          (Some(fdata), Some((gl, gdi))) => {
            let gid = gdi[cur_rows[gl]]
            sink.cnt0[gid] += 1
            sink.sum1[gid] += fdata[dr]
            sink.cnt1[gid] += 1
          }
          (_, Some((gl, gdi))) =>
            sink.update_aggs_at_gid(gdi[cur_rows[gl]], cur_rows)
          (_, None) => sink.push_tuple(cur_rows)
        }
        if sink.stopped {
          break
        }
      }
    }
    base += 64
  }
  if step_probed > 0 {
    stats.logical_hash_probes += step_probed
  }
  if touched > 0 {
    stats.rows_scanned += @types.valid_word_count(touched)
    stats.logical_rows_scanned += touched
  }
}

///|
fn leaf_in_array(lid : Int32, arr : FixedArray[Int32]) -> Bool {
  for x in arr {
    if x == lid {
      return true
    }
  }
  false
}

///|
fn eval_dleaf_single_pred(
  tag : Int32,
  dr : Int32,
  idata : FixedArray[Int32],
  iop : @sql.BinOp,
  irhs : Int32,
  irhs2 : Int32,
  iop2 : @sql.BinOp,
  sdata : FixedArray[Int32],
  sdid : Int32,
  fdata : FixedArray[Double],
  fop : @sql.BinOp,
  frhs : Double,
) -> Bool {
  if tag == 1 {
    eval_int_cmp(iop, idata[dr], irhs)
  } else if tag == 2 {
    sdata[dr] == sdid
  } else if tag == 3 {
    eval_float_cmp(fop, fdata[dr], frhs)
  } else if tag == 4 {
    let v = idata[dr]
    eval_int_cmp(iop, v, irhs) && eval_int_cmp(iop2, v, irhs2)
  } else {
    true
  }
}

///|
fn exec_0step_scan_into_sink(
  dleaf : HLeafBound,
  kh : HKeyRangeFilter?,
  cur_rows : FixedArray[Int32],
  sink : HolisticAggSink,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Unit raise @types.SqlOptError {
  let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
  let blk_sel = FixedArray::make(64, 0)
  let mut base = s0 >> 6 << 6
  while base < e0 && !sink.stopped {
    let cnt = fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
    for i in 0..<cnt {
      cur_rows[dleaf.leaf_id] = blk_sel[i]
      sink.push_tuple(cur_rows)
      if sink.stopped {
        break
      }
    }
    base += 64
  }
}

///|
fn extract_leaf_affine_col(
  e : HNumExpr,
  target_lid : Int32,
) -> (Double, Double, FixedArray[Double])? {
  match e {
    HFloatCol(leaf_id~, data~, has_nulls=false, ..) if leaf_id == target_lid =>
      Some((0.0, 1.0, data))
    HBin(
      op=Sub,
      l=HConst(val=c0, ..),
      r=HFloatCol(leaf_id~, data~, has_nulls=false, ..),
      ..
    ) if leaf_id == target_lid => Some((c0, -1.0, data))
    HBin(
      op=Sub,
      l=HFloatCol(leaf_id~, data~, has_nulls=false, ..),
      r=HConst(val=c0, ..),
      ..
    ) if leaf_id == target_lid => Some((-c0, 1.0, data))
    HBin(
      op=Add,
      l=HConst(val=c0, ..),
      r=HFloatCol(leaf_id~, data~, has_nulls=false, ..),
      ..
    )
    | HBin(
      op=Add,
      l=HFloatCol(leaf_id~, data~, has_nulls=false, ..),
      r=HConst(val=c0, ..),
      ..
    ) if leaf_id == target_lid => Some((c0, 1.0, data))
    HBin(
      op=Mul,
      l=HConst(val=c1, ..),
      r=HFloatCol(leaf_id~, data~, has_nulls=false, ..),
      ..
    )
    | HBin(
      op=Mul,
      l=HFloatCol(leaf_id~, data~, has_nulls=false, ..),
      r=HConst(val=c1, ..),
      ..
    ) if leaf_id == target_lid => Some((0.0, c1, data))
    _ => None
  }
}

///|
/// Recognizes general non-null bilinear `SUM(col_a * (c0 + c1 * col_b))` on `target_lid`.
fn extract_leaf_bilinear_fsum(
  ag : HAggKind,
  target_lid : Int32,
) -> (FixedArray[Double], Double, Double, FixedArray[Double])? {
  match ag {
    HASum(fe=HBin(op=Mul, l=lhs, r=rhs, ..), nonnull=true, ..) =>
      match lhs {
        HFloatCol(leaf_id~, data=adata, has_nulls=false, ..) if leaf_id ==
          target_lid =>
          match extract_leaf_affine_col(rhs, target_lid) {
            Some((c0, c1, bdata)) => Some((adata, c0, c1, bdata))
            None => None
          }
        _ =>
          match rhs {
            HFloatCol(leaf_id~, data=adata, has_nulls=false, ..) if leaf_id ==
              target_lid =>
              match extract_leaf_affine_col(lhs, target_lid) {
                Some((c0, c1, bdata)) => Some((adata, c0, c1, bdata))
                None => None
              }
            _ => None
          }
      }
    _ => None
  }
}

///|
priv struct HPKStepFast {
  kind : Int32 // 0: PK, 1: DirFilter(<=1), 2: DirMap1, 3: SemiBits, 4: AntiBits, 5: AntiEmptyPass
  kl : Int32
  kd : FixedArray[Int32]
  kv : FixedArray[UInt64]
  kn : Bool
  base_k : Int32
  min_k : Int32
  max_k : Int32
  pk_leaf : HLeafBound
  out_lid : Int32
  s0 : Int32
  e0 : Int32
  is_dense : Bool
  is_safe : Bool
  arr : FixedArray[Int32]
  kbits : FixedArray[UInt64]
  ptag : Int32
  sdids : FixedArray[Int32]
  sdid : Int32
  idata : FixedArray[Int32]
  iop : @sql.BinOp
  irhs : Int32
  fdata : FixedArray[Double]
  fop : @sql.BinOp
  frhs : Double
}

///|
/// Iterative zero-recursion driver for 1..6 1-to-1 steps containing at least one `LProbePK`
/// (plus mixed `DirFilter`/`DirMap1`/`LSemiAntiBits`) and optionally ending in `LProbeCSR`.
fn exec_pk_pipeline_into_sink(
  dleaf : HLeafBound,
  kh : HKeyRangeFilter?,
  steps : Array[HLinearStep],
  agg_live_mask : UInt64,
  g_base0 : Int32,
  g_base1 : Int32,
  cur_rows : FixedArray[Int32],
  sink : HolisticAggSink,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Bool raise @types.SqlOptError {
  let nsteps = steps.length()
  if nsteps == 0 {
    return false
  }
  let has_csr = steps[nsteps - 1] is LProbeCSR(..)
  let npk = if has_csr { nsteps - 1 } else { nsteps }
  if npk <= 0 || npk > 6 {
    return false
  }
  let mut has_any_pk = false
  for j in 0..<npk {
    match steps[j] {
      LProbePK(is_left_join=false, ..) => has_any_pk = true
      LHashLookup(
        is_left_join=false,
        lookup=EmptyLookup
        | DirFilter(max_mult=0 | 1, ..)
        | DirMap1(..),
        ..
      )
      | LSemiAntiBits(..) => ()
      _ => return false
    }
  }
  if !has_any_pk {
    return false
  }
  for j in 0..<npk {
    match steps[j] {
      LProbePK(is_left_join=false, pk_leaf~, ..) =>
        if pk_leaf.always_false || pk_leaf.s0 >= pk_leaf.e0 {
          return true
        }
      LHashLookup(is_left_join=false, lookup=EmptyLookup, ..) => return true
      LSemiAntiBits(is_anti=false, has_any=false, ..) => return true
      _ => ()
    }
  }
  let csr_leaf_opt : HLeafBound? = if has_csr {
    match steps[nsteps - 1] {
      LProbeCSR(csr_leaf~, ..) => {
        if csr_leaf.always_false || csr_leaf.s0 >= csr_leaf.e0 {
          return true
        }
        Some(csr_leaf)
      }
      _ => return false
    }
  } else {
    None
  }

  let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
  if s0 >= e0 {
    return true
  }
  let d_lid = dleaf.leaf_id
  let syns = dleaf.ct.synopses
  let nfp = dleaf.preds.length()
  let mut d_tag = 5
  let mut d_idata : FixedArray[Int32] = []
  let mut d_iop : @sql.BinOp = Eq
  let mut d_irhs = 0
  let mut d_iop2 : @sql.BinOp = Eq
  let mut d_irhs2 = 0
  let mut d_sdata : FixedArray[Int32] = []
  let mut d_sdid = 0
  let mut d_fdata : FixedArray[Double] = []
  let mut d_fop : @sql.BinOp = Eq
  let mut d_frhs = 0.0
  if nfp == 0 {
    d_tag = 0
  } else if nfp == 1 {
    match dleaf.preds[0] {
      BPIntConst(data~, has_nulls=false, op~, rhs~, ..) => {
        d_tag = 1
        d_idata = data
        d_iop = op
        d_irhs = rhs
      }
      BPStrEq(dict_ids~, has_nulls=false, dict_id~, ..) => {
        d_tag = 2
        d_sdata = dict_ids
        d_sdid = dict_id
      }
      BPFloatConst(data~, has_nulls=false, op~, rhs~, ..) => {
        d_tag = 3
        d_fdata = data
        d_fop = op
        d_frhs = rhs
      }
      _ => ()
    }
  } else if nfp == 2 {
    match (dleaf.preds[0], dleaf.preds[1]) {
      (
        BPIntConst(data=d1, has_nulls=false, base_col=bc1, op=op1, rhs=r1, ..),
        BPIntConst(has_nulls=false, base_col=bc2, op=op2, rhs=r2, ..),
      ) if bc1 == bc2 => {
        d_tag = 4
        d_idata = d1
        d_iop = op1
        d_irhs = r1
        d_iop2 = op2
        d_irhs2 = r2
      }
      _ => ()
    }
  }
  let blk_sel : FixedArray[Int32] = if d_tag == 5 {
    FixedArray::make(64, 0)
  } else {
    []
  }

  let dummy_step : HPKStepFast = {
    kind: 5,
    kl: 0,
    kd: [],
    kv: [],
    kn: false,
    base_k: 0,
    min_k: 0,
    max_k: -1,
    pk_leaf: dleaf,
    out_lid: -1,
    s0: 0,
    e0: 0,
    is_dense: false,
    is_safe: false,
    arr: [],
    kbits: [],
    ptag: 0,
    sdids: [],
    sdid: 0,
    idata: [],
    iop: Eq,
    irhs: 0,
    fdata: [],
    fop: Eq,
    frhs: 0.0,
  }
  let psteps = FixedArray::make(npk, dummy_step)
  for j in 0..<npk {
    match steps[j] {
      LProbePK(
        is_left_join=false,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        pk_leaf~,
        min_key~,
        max_key~,
        is_dense_id~,
        row_of_key~,
        ..
      ) => {
        let mut ptag = 4
        let mut sdids : FixedArray[Int32] = []
        let mut sdid = 0
        let mut idata : FixedArray[Int32] = []
        let mut iop : @sql.BinOp = Eq
        let mut irhs = 0
        let mut fdata : FixedArray[Double] = []
        let mut fop : @sql.BinOp = Eq
        let mut frhs = 0.0
        let pnp = pk_leaf.preds.length()
        if pnp == 0 {
          ptag = 0
        } else if pnp == 1 {
          match pk_leaf.preds[0] {
            BPStrEq(dict_ids~, has_nulls=false, dict_id~, ..) => {
              ptag = 1
              sdids = dict_ids
              sdid = dict_id
            }
            BPIntConst(data~, has_nulls=false, op~, rhs~, ..) => {
              ptag = 2
              idata = data
              iop = op
              irhs = rhs
            }
            BPFloatConst(data~, has_nulls=false, op~, rhs~, ..) => {
              ptag = 3
              fdata = data
              fop = op
              frhs = rhs
            }
            _ => ()
          }
        }
        psteps[j] = {
          ..dummy_step,
          kind: 0,
          kl: key_leaf,
          kd: key_data,
          kv: key_valid,
          kn: key_nulls,
          base_k: min_key,
          min_k: min_key,
          max_k: max_key,
          pk_leaf,
          out_lid: pk_leaf.leaf_id,
          s0: pk_leaf.s0,
          e0: pk_leaf.e0,
          is_dense: is_dense_id,
          is_safe: min_key >= -1000000000 && max_key <= 1000000000,
          arr: row_of_key,
          ptag,
          sdids,
          sdid,
          idata,
          iop,
          irhs,
          fdata,
          fop,
          frhs,
        }
      }
      LHashLookup(
        is_left_join=false,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        lookup=DirFilter(base_k~, min_k~, max_k~, dir_mult~, ..),
        ..
      ) =>
        psteps[j] = {
          ..dummy_step,
          kind: 1,
          kl: key_leaf,
          kd: key_data,
          kv: key_valid,
          kn: key_nulls,
          base_k,
          min_k,
          max_k,
          arr: dir_mult,
        }
      LHashLookup(
        is_left_join=false,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        lookup=DirMap1(base_k~, min_k~, max_k~, live_leaf~, dir_row~),
        ..
      ) =>
        psteps[j] = {
          ..dummy_step,
          kind: 2,
          kl: key_leaf,
          kd: key_data,
          kv: key_valid,
          kn: key_nulls,
          base_k,
          min_k,
          max_k,
          out_lid: live_leaf,
          arr: dir_row,
        }
      LSemiAntiBits(
        is_anti~,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        base_k~,
        min_k~,
        max_k~,
        has_any~,
        kbits~,
      ) =>
        psteps[j] = if !has_any {
          dummy_step
        } else {
          {
            ..dummy_step,
            kind: if is_anti {
              4
            } else {
              3
            },
            kl: key_leaf,
            kd: key_data,
            kv: key_valid,
            kn: key_nulls,
            base_k,
            min_k,
            max_k,
            kbits,
          }
        }
      _ => return false
    }
  }

  let mut c_kl = 0
  let mut c_kd : FixedArray[Int32] = []
  let mut c_kv : FixedArray[UInt64] = []
  let mut c_kn = false
  let mut c_lid = -1
  let mut c_min = 0
  let mut c_max = -1
  let mut c_off : FixedArray[Int32] = []
  let mut c_s0 = 0
  let mut c_e0 = 0
  let mut c_nrows = 0
  let mut c_ptag = 0
  let mut c_idata : FixedArray[Int32] = []
  let mut c_iop : @sql.BinOp = Eq
  let mut c_irhs = 0
  let mut c_sdids : FixedArray[Int32] = []
  let mut c_sdid = 0
  let mut hoist_csr = false
  let mut csr_dead = false
  let mut csr_bilinear : (
    FixedArray[Double],
    Double,
    Double,
    FixedArray[Double],
  )? = None
  let mut csr_cnt_fsum : FixedArray[Double]? = None
  let mut c_touched = 0
  if has_csr {
    match (steps[nsteps - 1], csr_leaf_opt) {
      (
        LProbeCSR(key_leaf~, key_data~, key_valid~, key_nulls~, csr~, ..),
        Some(cl),
      ) => {
        c_kl = key_leaf
        c_kd = key_data
        c_kv = key_valid
        c_kn = key_nulls
        c_lid = cl.leaf_id
        c_min = csr.min_key
        c_max = csr.max_key
        c_off = csr.offsets
        c_s0 = cl.s0
        c_e0 = cl.e0
        c_nrows = cl.ct.nrows
        hoist_csr = sink.group_hoistable_over_csr(
          c_lid,
          csr.col_idx,
          g_base0,
          g_base1,
        )
        csr_dead = ((agg_live_mask >> c_lid) & 1UL) == 0UL
        let cnp = cl.preds.length()
        if cnp == 0 {
          c_ptag = 0
        } else if cnp == 1 {
          match cl.preds[0] {
            BPIntConst(data~, has_nulls=false, op~, rhs~, ..) => {
              c_ptag = 1
              c_idata = data
              c_iop = op
              c_irhs = rhs
            }
            BPStrEq(dict_ids~, has_nulls=false, dict_id~, ..) => {
              c_ptag = 2
              c_sdids = dict_ids
              c_sdid = dict_id
            }
            _ => c_ptag = 3
          }
        } else {
          c_ptag = 3
        }
        if sink.aggs.length() == 1 {
          csr_bilinear = extract_leaf_bilinear_fsum(sink.aggs[0], c_lid)
        } else if sink.aggs.length() == 2 && sink.aggs[0] is HACountStar {
          match sink.aggs[1] {
            HASum(
              fe=HFloatCol(leaf_id=fl, data=fdata, has_nulls=false, ..),
              nonnull=true,
              ..
            ) if fl == c_lid => csr_cnt_fsum = Some(fdata)
            _ => ()
          }
        }
      }
      _ => return false
    }
  }

  let dd_pair : (Int32, FixedArray[Int32])? = match sink.gmode {
    GStrDictDirect(leaf_id=gl, dict_ids=gdi, needs_seen=false, ..) =>
      Some((gl, gdi))
    _ => None
  }
  let mut logical_probes = 0
  let mut hash_probed = 0
  let mut base = s0 >> 6 << 6
  while base < e0 && !sink.stopped {
    let mut all_pass = false
    let cnt = if d_tag == 5 {
      fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
    } else {
      let w = base >> 6
      if !check_word_kr_bound(kh, syns, w) {
        base += 64
        continue
      }
      if d_tag == 0 {
        all_pass = true
      } else if d_tag == 4 {
        let z0 = check_bound_pred_synopsis(dleaf.preds[0], syns, w)
        if z0 < 0 {
          base += 64
          continue
        }
        let z1 = check_bound_pred_synopsis(dleaf.preds[1], syns, w)
        if z1 < 0 {
          base += 64
          continue
        }
        all_pass = z0 > 0 && z1 > 0
      } else {
        let z = check_bound_pred_synopsis(dleaf.preds[0], syns, w)
        if z < 0 {
          base += 64
          continue
        }
        all_pass = z > 0
      }
      stats.rows_scanned += 1
      stats.logical_rows_scanned += (if e0 < base + 64 {
          e0
        } else {
          base + 64
        }) -
        (if s0 > base { s0 } else { base })
      -1
    }
    let b_lo = if s0 > base { s0 } else { base }
    let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
    let iter_n = if d_tag == 5 { cnt } else { b_hi - b_lo }
    for i in 0..<iter_n {
      let dr = if d_tag == 5 { blk_sel[i] } else { b_lo + i }
      if d_tag != 5 &&
        !all_pass &&
        !eval_dleaf_single_pred(
          d_tag, dr, d_idata, d_iop, d_irhs, d_irhs2, d_iop2, d_sdata, d_sdid, d_fdata,
          d_fop, d_frhs,
        ) {
        continue
      }
      cur_rows[d_lid] = dr
      let mut ok = true
      for j in 0..<npk {
        let st = psteps[j]
        let sk = st.kind
        if sk == 5 {
          logical_probes += 1
          continue
        }
        let kr = cur_rows[st.kl]
        let key_ok = kr >= 0 && (!st.kn || @types.bitmap_is_valid(st.kv, kr))
        if sk == 0 {
          if !key_ok {
            ok = false
            break
          }
          let kv = st.kd[kr]
          if kv < st.min_k || kv > st.max_k {
            ok = false
            break
          }
          logical_probes += 1
          let off = if st.is_safe {
            @verified.direct_hash_offset_safe(kv, st.min_k, st.max_k)
          } else {
            kv - st.min_k
          }
          let pr = if st.is_dense { off } else { st.arr[off] }
          if pr < st.s0 || pr >= st.e0 {
            ok = false
            break
          }
          let pt = st.ptag
          if pt == 1 {
            if st.sdids[pr] != st.sdid {
              ok = false
              break
            }
          } else if pt == 2 {
            if !eval_int_cmp(st.iop, st.idata[pr], st.irhs) {
              ok = false
              break
            }
          } else if pt == 3 {
            if !eval_float_cmp(st.fop, st.fdata[pr], st.frhs) {
              ok = false
              break
            }
          } else if pt == 4 {
            if !eval_bound_preds_row(st.pk_leaf, pr, catalog, stats) {
              ok = false
              break
            }
          }
          cur_rows[st.out_lid] = pr
        } else if sk == 1 {
          logical_probes += 1
          hash_probed += 1
          if !key_ok {
            ok = false
            break
          }
          let kv = st.kd[kr]
          if kv < st.min_k || kv > st.max_k || st.arr[kv - st.base_k] <= 0 {
            ok = false
            break
          }
        } else if sk == 2 {
          logical_probes += 1
          hash_probed += 1
          if !key_ok {
            ok = false
            break
          }
          let kv = st.kd[kr]
          if kv < st.min_k || kv > st.max_k {
            ok = false
            break
          }
          let br = st.arr[kv - st.base_k]
          if br < 0 {
            ok = false
            break
          }
          cur_rows[st.out_lid] = br
        } else {
          logical_probes += 1
          hash_probed += 1
          let is_anti = sk == 4
          if !key_ok {
            if !is_anti {
              ok = false
              break
            }
          } else {
            let kv = st.kd[kr]
            let matched = if kv >= st.min_k && kv <= st.max_k {
              let d = kv - st.base_k
              ((st.kbits[d >> 6] >> (d & 63)) & 1UL) != 0UL
            } else {
              false
            }
            if matched == is_anti {
              ok = false
              break
            }
          }
        }
      }
      if !ok {
        continue
      }
      if !has_csr {
        match dd_pair {
          Some((gl, gdi)) =>
            sink.update_aggs_at_gid(gdi[cur_rows[gl]], cur_rows)
          None => sink.push_tuple(cur_rows)
        }
        if sink.stopped {
          break
        }
        continue
      }
      let kr = cur_rows[c_kl]
      if kr < 0 || (c_kn && !@types.bitmap_is_valid(c_kv, kr)) {
        continue
      }
      let kv = c_kd[kr]
      if kv < c_min || kv > c_max {
        continue
      }
      logical_probes += 1
      let kd = kv - c_min
      let r_lo = if c_off[kd] < c_s0 { c_s0 } else { c_off[kd] }
      let r_len = @verified.csr_probe_run_len(
        c_off[kd],
        c_off[kd + 1],
        c_s0,
        c_e0,
        c_nrows,
      )
      if r_len <= 0 {
        continue
      }
      let r_hi = r_lo + r_len
      c_touched += 1
      if hoist_csr {
        if c_ptag == 0 {
          cur_rows[c_lid] = r_lo
          let gid = match dd_pair {
            Some((gl, gdi)) => gdi[cur_rows[gl]]
            None => sink.resolve_gid(cur_rows)
          }
          if gid < 0 {
            break
          }
          if csr_dead {
            sink.add_mult_at_gid(gid, r_hi - r_lo, cur_rows)
          } else {
            match csr_bilinear {
              Some((adata, c0, c1, bdata)) => {
                let mut acc = 0.0
                for r in r_lo..<r_hi {
                  acc += adata[r] * (c0 + c1 * bdata[r])
                }
                sink.sum0[gid] += acc
                sink.cnt0[gid] += r_hi - r_lo
              }
              None =>
                match csr_cnt_fsum {
                  Some(fdata) => {
                    let mut acc = 0.0
                    for r in r_lo..<r_hi {
                      acc += fdata[r]
                    }
                    let rc = r_hi - r_lo
                    sink.cnt0[gid] += rc
                    sink.sum1[gid] += acc
                    sink.cnt1[gid] += rc
                  }
                  None => {
                    sink.update_aggs_at_gid(gid, cur_rows)
                    for r in (r_lo + 1)..<r_hi {
                      cur_rows[c_lid] = r
                      sink.update_aggs_at_gid(gid, cur_rows)
                    }
                  }
                }
            }
          }
        } else {
          let mut gid = -1
          match (c_ptag, csr_bilinear) {
            (1, Some((adata, c0, c1, bdata))) => {
              let mut acc = 0.0
              let mut mc = 0
              for r in r_lo..<r_hi {
                if eval_int_cmp(c_iop, c_idata[r], c_irhs) {
                  acc += adata[r] * (c0 + c1 * bdata[r])
                  mc += 1
                }
              }
              if mc > 0 {
                cur_rows[c_lid] = r_lo
                gid = match dd_pair {
                  Some((gl, gdi)) => gdi[cur_rows[gl]]
                  None => sink.resolve_gid(cur_rows)
                }
                if gid < 0 {
                  break
                }
                sink.sum0[gid] += acc
                sink.cnt0[gid] += mc
              }
            }
            _ =>
              match csr_leaf_opt {
                Some(cl) =>
                  for r in r_lo..<r_hi {
                    let ok_c = if c_ptag == 1 {
                      eval_int_cmp(c_iop, c_idata[r], c_irhs)
                    } else if c_ptag == 2 {
                      c_sdids[r] == c_sdid
                    } else {
                      eval_bound_preds_row(cl, r, catalog, stats)
                    }
                    if ok_c {
                      cur_rows[c_lid] = r
                      if gid < 0 {
                        gid = match dd_pair {
                          Some((gl, gdi)) => gdi[cur_rows[gl]]
                          None => sink.resolve_gid(cur_rows)
                        }
                        if gid < 0 {
                          break
                        }
                      }
                      sink.update_aggs_at_gid(gid, cur_rows)
                    }
                  }
                None => ()
              }
          }
          if sink.stopped {
            break
          }
        }
      } else {
        match csr_leaf_opt {
          Some(cl) =>
            for r in r_lo..<r_hi {
              let ok_c = if c_ptag == 0 {
                true
              } else if c_ptag == 1 {
                eval_int_cmp(c_iop, c_idata[r], c_irhs)
              } else if c_ptag == 2 {
                c_sdids[r] == c_sdid
              } else {
                eval_bound_preds_row(cl, r, catalog, stats)
              }
              if ok_c {
                cur_rows[c_lid] = r
                sink.push_tuple(cur_rows)
                if sink.stopped {
                  break
                }
              }
            }
          None => ()
        }
      }
    }
    base += 64
  }
  if hash_probed > 0 {
    stats.hash_probes += @types.valid_word_count(hash_probed)
  }
  if logical_probes > 0 {
    stats.logical_hash_probes += logical_probes
  }
  if c_touched > 0 {
    match steps[nsteps - 1] {
      LProbeCSR(..) as cn => cn.touched_runs += c_touched
      _ => ()
    }
  }
  flush_linear_csr_stats(steps, stats)
  true
}

///|
fn exec_general_steps_into_sink(
  dleaf : HLeafBound,
  kh : HKeyRangeFilter?,
  steps : Array[HLinearStep],
  cur_rows : FixedArray[Int32],
  sink : HolisticAggSink,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Unit raise @types.SqlOptError {
  let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
  if s0 >= e0 {
    return
  }
  let mut has_hash_step = false
  for st in steps {
    if st is LHashLookup(..) || st is LSemiAntiBits(..) {
      has_hash_step = true
      break
    }
  }
  let blk_sel = FixedArray::make(64, 0)
  let mut gen_probes = 0
  let mut base = s0 >> 6 << 6
  while base < e0 && !sink.stopped {
    let cnt = fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
    gen_probes += cnt
    for i in 0..<cnt {
      cur_rows[dleaf.leaf_id] = blk_sel[i]
      exec_steps_for_sink(0, steps, cur_rows, sink, catalog, stats)
      if sink.stopped {
        break
      }
    }
    base += 64
  }
  if gen_probes > 0 && !steps.is_empty() {
    if has_hash_step {
      stats.hash_probes += @types.valid_word_count(gen_probes)
    }
    stats.logical_hash_probes += gen_probes * steps.length()
  }
  flush_linear_csr_stats(steps, stats)
}

///|
/// Iterative zero-recursion, zero-`blk_sel` execution engine for general multi-hop static index
/// pipelines mixing `LProbePK`, `LProbeUnclusteredCSR`, `LProbeCSR`, and `LSemiAnti*` steps.
fn exec_static_index_pipeline_into_sink(
  dleaf : HLeafBound,
  kh : HKeyRangeFilter?,
  steps : Array[HLinearStep],
  agg_live_mask : UInt64,
  g_base0 : Int32,
  g_base1 : Int32,
  cur_rows : FixedArray[Int32],
  sink : HolisticAggSink,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Bool raise @types.SqlOptError {
  let nsteps = steps.length()
  if nsteps <= 0 || nsteps > 7 {
    return false
  }
  if nsteps == 1 {
    match steps[0] {
      LSemiAntiCSR(..) | LSemiAntiOffsets(..) | LSemiAntiUnclusteredCSR(..) =>
        return false
      _ => ()
    }
  }
  for st in steps {
    match st {
      LProbePK(is_left_join=false, pk_leaf=lf, ..)
      | LProbeCSR(csr_leaf=lf, ..)
      | LProbeUnclusteredCSR(is_left_join=false, u_leaf=lf, ..) =>
        if lf.always_false || lf.s0 >= lf.e0 {
          return true
        }
      LSemiAntiOffsets(..) | LSemiAntiCSR(..) | LSemiAntiUnclusteredCSR(..) =>
        ()
      LHashLookup(is_left_join=false, lookup=DirChain(..), ..) => ()
      _ => return false
    }
  }
  let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
  if s0 >= e0 {
    return true
  }

  let trail_idx = nsteps - 1
  let mut hoist_trail_csr = false
  let mut tc_kl = 0
  let mut tc_kd : FixedArray[Int32] = []
  let mut tc_kv : FixedArray[UInt64] = []
  let mut tc_kn = false
  let mut tc_lid = -1
  let mut tc_min_u = 0U
  let mut tc_span_u = 0U
  let mut tc_off : FixedArray[Int32] = []
  let mut tc_s0 = 0
  let mut tc_e0 = 0
  let mut tc_ptag = 0
  let mut tc_idata : FixedArray[Int32] = []
  let mut tc_iop : @sql.BinOp = Eq
  let mut tc_irhs = 0
  let mut tc_dead = false
  let mut tc_bilinear : (FixedArray[Double], Double, Double, FixedArray[Double])? = None
  let mut tc_cnt_fsum : FixedArray[Double]? = None
  let mut tc_touched = 0
  match steps[trail_idx] {
    LProbeCSR(key_leaf~, key_data~, key_valid~, key_nulls~, csr_leaf~, csr~, ..) =>
      if sink.group_hoistable_over_csr(
          csr_leaf.leaf_id,
          csr.col_idx,
          g_base0,
          g_base1,
        ) &&
        (
          csr_leaf.preds.is_empty() ||
          (
            csr_leaf.preds.length() == 1 &&
            csr_leaf.preds[0] is BPIntConst(has_nulls=false, ..)
          )
        ) {
        hoist_trail_csr = true
        tc_kl = key_leaf
        tc_kd = key_data
        tc_kv = key_valid
        tc_kn = key_nulls
        tc_lid = csr_leaf.leaf_id
        tc_min_u = csr.min_key.reinterpret_as_uint()
        tc_span_u = csr.max_key.reinterpret_as_uint() - tc_min_u
        tc_off = csr.offsets
        tc_s0 = csr_leaf.s0
        tc_e0 = csr_leaf.e0
        tc_dead = ((agg_live_mask >> tc_lid) & 1UL) == 0UL
        if csr_leaf.preds.length() == 1 {
          match csr_leaf.preds[0] {
            BPIntConst(data~, op~, rhs~, ..) => {
              tc_ptag = 1
              tc_idata = data
              tc_iop = op
              tc_irhs = rhs
            }
            _ => ()
          }
        }
        if sink.aggs.length() == 1 {
          tc_bilinear = extract_leaf_bilinear_fsum(sink.aggs[0], tc_lid)
        } else if sink.aggs.length() == 2 && sink.aggs[0] is HACountStar {
          match sink.aggs[1] {
            HASum(
              fe=HFloatCol(leaf_id=fl, data=fdata, has_nulls=false, ..),
              nonnull=true,
              ..
            ) if fl == tc_lid => tc_cnt_fsum = Some(fdata)
            _ => ()
          }
        }
      }
    _ => ()
  }

  let eff_steps = if hoist_trail_csr { trail_idx } else { nsteps }
  let dd_pair : (Int32, FixedArray[Int32])? = match sink.gmode {
    GStrDictDirect(leaf_id=gl, dict_ids=gdi, needs_seen=false, ..) =>
      Some((gl, gdi))
    _ => None
  }

  let d_lid = dleaf.leaf_id
  let syns = dleaf.ct.synopses
  let nfp = dleaf.preds.length()
  let mut d_tag = 5
  let mut d_idata : FixedArray[Int32] = []
  let mut d_iop : @sql.BinOp = Eq
  let mut d_irhs = 0
  let mut d_iop2 : @sql.BinOp = Eq
  let mut d_irhs2 = 0
  let mut d_sdata : FixedArray[Int32] = []
  let mut d_sdid = 0
  let mut d_fdata : FixedArray[Double] = []
  let mut d_fop : @sql.BinOp = Eq
  let mut d_frhs = 0.0
  if nfp == 0 {
    d_tag = 0
  } else if nfp == 1 {
    match dleaf.preds[0] {
      BPIntConst(data~, has_nulls=false, op~, rhs~, ..) => {
        d_tag = 1
        d_idata = data
        d_iop = op
        d_irhs = rhs
      }
      BPStrEq(dict_ids~, has_nulls=false, dict_id~, ..) => {
        d_tag = 2
        d_sdata = dict_ids
        d_sdid = dict_id
      }
      BPFloatConst(data~, has_nulls=false, op~, rhs~, ..) => {
        d_tag = 3
        d_fdata = data
        d_fop = op
        d_frhs = rhs
      }
      _ => ()
    }
  } else if nfp == 2 {
    match (dleaf.preds[0], dleaf.preds[1]) {
      (
        BPIntConst(data=d1, has_nulls=false, base_col=bc1, op=op1, rhs=r1, ..),
        BPIntConst(has_nulls=false, base_col=bc2, op=op2, rhs=r2, ..),
      ) if bc1 == bc2 => {
        d_tag = 4
        d_idata = d1
        d_iop = op1
        d_irhs = r1
        d_iop2 = op2
        d_irhs2 = r2
      }
      _ => ()
    }
  }
  let blk_sel : FixedArray[Int32] = if d_tag == 5 {
    FixedArray::make(64, 0)
  } else {
    []
  }

  if nsteps == 1 {
    match steps[0] {
      LSemiAntiOffsets(..) | LSemiAntiCSR(..) | LSemiAntiUnclusteredCSR(..) => {
        let dd_pair : (Int32, FixedArray[Int32])? = match sink.gmode {
          GStrDictDirect(leaf_id=gl, dict_ids=gdi, needs_seen=false, ..) =>
            Some((gl, gdi))
          _ => None
        }
        let cnt_only = sink.aggs.length() == 1 && sink.aggs[0] is HACountStar
        let mut step_tag = 0
        let mut s_is_anti = false
        let mut s_key_leaf = 0
        let mut s_key_data : FixedArray[Int32] = []
        let mut s_key_valid : FixedArray[UInt64] = []
        let mut s_key_nulls = false
        let mut s_min_key = 0
        let mut s_max_key = -1
        let mut s_offsets : FixedArray[Int32] = []
        let mut s_csr_leaf : HLeafBound = dleaf
        let mut s_csr : @types.ClusteredCSR? = None
        let mut s_u_leaf : HLeafBound = dleaf
        let mut s_ucsr : @types.UnclusteredCSR? = None
        let mut s_col_cmp : (FixedArray[Int32], @sql.BinOp, FixedArray[Int32])? = None
        let mut touched = 0
        match steps[0] {
          LSemiAntiOffsets(
            is_anti~,
            key_leaf~,
            key_data~,
            key_valid~,
            key_nulls~,
            min_key~,
            max_key~,
            offsets~,
            ..
          ) => {
            step_tag = 0
            s_is_anti = is_anti
            s_key_leaf = key_leaf
            s_key_data = key_data
            s_key_valid = key_valid
            s_key_nulls = key_nulls
            s_min_key = min_key
            s_max_key = max_key
            s_offsets = offsets
          }
          LSemiAntiCSR(
            is_anti~,
            key_leaf~,
            key_data~,
            key_valid~,
            key_nulls~,
            csr_leaf~,
            csr~,
            col_cmp~,
            ..
          ) => {
            step_tag = 1
            s_is_anti = is_anti
            s_key_leaf = key_leaf
            s_key_data = key_data
            s_key_valid = key_valid
            s_key_nulls = key_nulls
            s_csr_leaf = csr_leaf
            s_csr = Some(csr)
            s_col_cmp = col_cmp
          }
          LSemiAntiUnclusteredCSR(
            is_anti~,
            key_leaf~,
            key_data~,
            key_valid~,
            key_nulls~,
            u_leaf~,
            ucsr~,
            col_cmp~,
            ..
          ) => {
            step_tag = 2
            s_is_anti = is_anti
            s_key_leaf = key_leaf
            s_key_data = key_data
            s_key_valid = key_valid
            s_key_nulls = key_nulls
            s_u_leaf = u_leaf
            s_ucsr = Some(ucsr)
            s_col_cmp = col_cmp
          }
          _ => ()
        }
        let cs_min = match s_csr {
          Some(c) => c.min_key
          None => 0
        }
        let cs_max = match s_csr {
          Some(c) => c.max_key
          None => -1
        }
        let cs_off : FixedArray[Int32] = match s_csr {
          Some(c) => c.offsets
          None => []
        }
        let cs_s0 = s_csr_leaf.s0
        let cs_e0 = s_csr_leaf.e0
        let cs_ok = !s_csr_leaf.always_false && cs_s0 < cs_e0
        let cs_no_preds = s_csr_leaf.preds.is_empty()
        let u_min = match s_ucsr {
          Some(u) => u.min_key
          None => 0
        }
        let u_max = match s_ucsr {
          Some(u) => u.max_key
          None => -1
        }
        let u_off : FixedArray[Int32] = match s_ucsr {
          Some(u) => u.offsets
          None => []
        }
        let u_rids : FixedArray[Int32] = match s_ucsr {
          Some(u) => u.row_ids
          None => []
        }
        let us0 = s_u_leaf.s0
        let ue0 = s_u_leaf.e0
        let u_ok = !s_u_leaf.always_false && us0 < ue0
        let u_no_p = s_u_leaf.preds.is_empty()
        let mut ptag = 0
        let mut pdata : FixedArray[Int32] = []
        let mut pop : @sql.BinOp = Eq
        let mut prhs = 0
        if s_u_leaf.preds.length() == 1 {
          match s_u_leaf.preds[0] {
            BPIntConst(data~, has_nulls=false, op~, rhs~, ..) => {
              ptag = 1
              pdata = data
              pop = op
              prhs = rhs
            }
            BPStrEq(dict_ids~, has_nulls=false, dict_id~, ..) => {
              ptag = 2
              pdata = dict_ids
              prhs = dict_id
            }
            _ => ()
          }
        }
        let mut step_probed = 0
        let mut base = s0 >> 6 << 6
        while base < e0 && !sink.stopped {
          let mut all_pass = false
          let cnt = if d_tag == 5 {
            fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
          } else {
            let w = base >> 6
            if !check_word_kr_bound(kh, syns, w) {
              base += 64
              continue
            }
            if d_tag == 0 {
              all_pass = true
            } else if d_tag == 4 {
              let z0 = check_bound_pred_synopsis(dleaf.preds[0], syns, w)
              if z0 < 0 {
                base += 64
                continue
              }
              let z1 = check_bound_pred_synopsis(dleaf.preds[1], syns, w)
              if z1 < 0 {
                base += 64
                continue
              }
              all_pass = z0 > 0 && z1 > 0
            } else {
              let z = check_bound_pred_synopsis(dleaf.preds[0], syns, w)
              if z < 0 {
                base += 64
                continue
              }
              all_pass = z > 0
            }
            stats.rows_scanned += 1
            stats.logical_rows_scanned += (if e0 < base + 64 {
                e0
              } else {
                base + 64
              }) -
              (if s0 > base { s0 } else { base })
            -1
          }
          let b_lo = if s0 > base { s0 } else { base }
          let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
          let iter_n = if d_tag == 5 { cnt } else { b_hi - b_lo }
          for i in 0..<iter_n {
            let dr = if d_tag == 5 { blk_sel[i] } else { b_lo + i }
            if d_tag != 5 &&
              !all_pass &&
              !eval_dleaf_single_pred(
                d_tag, dr, d_idata, d_iop, d_irhs, d_irhs2, d_iop2, d_sdata, d_sdid,
                d_fdata, d_fop, d_frhs,
              ) {
              continue
            }
            cur_rows[d_lid] = dr
            step_probed += 1
            let mut matched = false
            if step_tag == 0 {
              let kr = cur_rows[s_key_leaf]
              if kr >= 0 &&
                (!s_key_nulls || @types.bitmap_is_valid(s_key_valid, kr)) {
                let kv = s_key_data[kr]
                if kv >= s_min_key && kv <= s_max_key {
                  let kd = kv - s_min_key
                  touched += 1
                  matched = s_offsets[kd + 1] > s_offsets[kd]
                }
              }
            } else if step_tag == 1 {
              let kr = cur_rows[s_key_leaf]
              if kr >= 0 &&
                (!s_key_nulls || @types.bitmap_is_valid(s_key_valid, kr)) {
                let kv = s_key_data[kr]
                if cs_ok && kv >= cs_min && kv <= cs_max {
                  let kd = kv - cs_min
                  let mut r_lo = cs_off[kd]
                  let mut r_hi = cs_off[kd + 1]
                  if r_lo < cs_s0 {
                    r_lo = cs_s0
                  }
                  if r_hi > cs_e0 {
                    r_hi = cs_e0
                  }
                  if r_lo < r_hi {
                    touched += 1
                    if cs_no_preds {
                      matched = true
                    } else {
                      match s_col_cmp {
                        Some((dl, cop, dr_col)) =>
                          for cr_idx in r_lo..<r_hi {
                            if eval_int_cmp(cop, dl[cr_idx], dr_col[cr_idx]) {
                              matched = true
                              break
                            }
                          }
                        None =>
                          for cr_idx in r_lo..<r_hi {
                            if eval_bound_preds_row(
                                s_csr_leaf, cr_idx, catalog, stats,
                              ) {
                              matched = true
                              break
                            }
                          }
                      }
                    }
                  }
                }
              }
            } else {
              let kr = cur_rows[s_key_leaf]
              if kr >= 0 &&
                (!s_key_nulls || @types.bitmap_is_valid(s_key_valid, kr)) {
                let kv = s_key_data[kr]
                if u_ok && kv >= u_min && kv <= u_max {
                  let kd = kv - u_min
                  let p_lo = u_off[kd]
                  let p_hi = u_off[kd + 1]
                  if p_lo < p_hi {
                    touched += 1
                    if u_no_p {
                      matched = true
                    } else {
                      match s_col_cmp {
                        Some((dl, cop, dr_col)) =>
                          for pi in p_lo..<p_hi {
                            let rr = u_rids[pi]
                            if rr >= us0 &&
                              rr < ue0 &&
                              eval_int_cmp(cop, dl[rr], dr_col[rr]) {
                              matched = true
                              break
                            }
                          }
                        None =>
                          if ptag == 1 {
                            for pi in p_lo..<p_hi {
                              let rr = u_rids[pi]
                              if rr >= us0 &&
                                rr < ue0 &&
                                eval_int_cmp(pop, pdata[rr], prhs) {
                                matched = true
                                break
                              }
                            }
                          } else if ptag == 2 {
                            for pi in p_lo..<p_hi {
                              let rr = u_rids[pi]
                              if rr >= us0 && rr < ue0 && pdata[rr] == prhs {
                                matched = true
                                break
                              }
                            }
                          } else {
                            for pi in p_lo..<p_hi {
                              let rr = u_rids[pi]
                              if rr >= us0 &&
                                rr < ue0 &&
                                eval_bound_preds_row(
                                  s_u_leaf, rr, catalog, stats,
                                ) {
                                matched = true
                                break
                              }
                            }
                          }
                      }
                    }
                  }
                }
              }
            }
            if matched != s_is_anti {
              match dd_pair {
                Some((gl, gdi)) => {
                  let gid = gdi[cur_rows[gl]]
                  if cnt_only {
                    sink.cnt0[gid] += 1
                  } else {
                    sink.update_aggs_at_gid(gid, cur_rows)
                  }
                }
                None => sink.push_tuple(cur_rows)
              }
            }
          }
          base += 64
        }
        if touched > 0 {
          match steps[0] {
            LSemiAntiOffsets(..) as so => so.touched_runs += touched
            LSemiAntiCSR(..) as sa => sa.touched_runs += touched
            LSemiAntiUnclusteredCSR(..) as su => su.touched_runs += touched
            _ => ()
          }
        }
        if step_probed > 0 {
          stats.logical_hash_probes += step_probed
        }
        flush_linear_csr_stats(steps, stats)
        return true
      }
      _ => ()
    }
  }

  let cur_p = FixedArray::make(8, 0)
  let end_p = FixedArray::make(8, 0)
  let mut logical_probes = 0
  let mut base = s0 >> 6 << 6

  while base < e0 && !sink.stopped {
    let mut all_pass = false
    let cnt = if d_tag == 5 {
      fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
    } else {
      let w = base >> 6
      if !check_word_kr_bound(kh, syns, w) {
        base += 64
        continue
      }
      if d_tag == 0 {
        all_pass = true
      } else if d_tag == 4 {
        let z0 = check_bound_pred_synopsis(dleaf.preds[0], syns, w)
        if z0 < 0 {
          base += 64
          continue
        }
        let z1 = check_bound_pred_synopsis(dleaf.preds[1], syns, w)
        if z1 < 0 {
          base += 64
          continue
        }
        all_pass = z0 > 0 && z1 > 0
      } else {
        let z = check_bound_pred_synopsis(dleaf.preds[0], syns, w)
        if z < 0 {
          base += 64
          continue
        }
        all_pass = z > 0
      }
      stats.rows_scanned += 1
      stats.logical_rows_scanned += (if e0 < base + 64 {
          e0
        } else {
          base + 64
        }) -
        (if s0 > base { s0 } else { base })
      -1
    }
    let b_lo = if s0 > base { s0 } else { base }
    let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
    let iter_n = if d_tag == 5 { cnt } else { b_hi - b_lo }

    for i in 0..<iter_n {
      let dr = if d_tag == 5 { blk_sel[i] } else { b_lo + i }
      if d_tag != 5 &&
        !all_pass &&
        !eval_dleaf_single_pred(
          d_tag, dr, d_idata, d_iop, d_irhs, d_irhs2, d_iop2, d_sdata, d_sdid, d_fdata,
          d_fop, d_frhs,
        ) {
        continue
      }
      cur_rows[d_lid] = dr

      let mut si = 0
      let mut mode = 0
      while si >= 0 && !sink.stopped {
        if si == eff_steps {
          if !hoist_trail_csr {
            match dd_pair {
              Some((gl, gdi)) =>
                sink.update_aggs_at_gid(gdi[cur_rows[gl]], cur_rows)
              None => sink.push_tuple(cur_rows)
            }
          } else {
            let kr = cur_rows[tc_kl]
            if kr >= 0 && (!tc_kn || @types.bitmap_is_valid(tc_kv, kr)) {
              let d_u = tc_kd[kr].reinterpret_as_uint() - tc_min_u
              if d_u <= tc_span_u {
                logical_probes += 1
                let kd = d_u.reinterpret_as_int()
                let mut r_lo = tc_off[kd]
                let mut r_hi = tc_off[kd + 1]
                if r_lo < tc_s0 {
                  r_lo = tc_s0
                }
                if r_hi > tc_e0 {
                  r_hi = tc_e0
                }
                if r_lo < r_hi {
                  tc_touched += 1
                  if tc_ptag == 0 {
                    cur_rows[tc_lid] = r_lo
                    let gid = match dd_pair {
                      Some((gl, gdi)) => gdi[cur_rows[gl]]
                      None => sink.resolve_gid(cur_rows)
                    }
                    if gid >= 0 {
                      if tc_dead {
                        sink.add_mult_at_gid(gid, r_hi - r_lo, cur_rows)
                      } else {
                        match tc_bilinear {
                          Some((adata, c0, c1, bdata)) => {
                            let mut acc = 0.0
                            for r in r_lo..<r_hi {
                              acc += adata[r] * (c0 + c1 * bdata[r])
                            }
                            sink.sum0[gid] += acc
                            sink.cnt0[gid] += r_hi - r_lo
                          }
                          None =>
                            match tc_cnt_fsum {
                              Some(fdata) => {
                                let mut acc = 0.0
                                for r in r_lo..<r_hi {
                                  acc += fdata[r]
                                }
                                let rc = r_hi - r_lo
                                sink.cnt0[gid] += rc
                                sink.sum1[gid] += acc
                                sink.cnt1[gid] += rc
                              }
                              None => {
                                sink.update_aggs_at_gid(gid, cur_rows)
                                for r in (r_lo + 1)..<r_hi {
                                  cur_rows[tc_lid] = r
                                  sink.update_aggs_at_gid(gid, cur_rows)
                                }
                              }
                            }
                        }
                      }
                    }
                  } else {
                    match tc_bilinear {
                      Some((adata, c0, c1, bdata)) => {
                        let mut acc = 0.0
                        let mut mc = 0
                        for r in r_lo..<r_hi {
                          if eval_int_cmp(tc_iop, tc_idata[r], tc_irhs) {
                            acc += adata[r] * (c0 + c1 * bdata[r])
                            mc += 1
                          }
                        }
                        if mc > 0 {
                          cur_rows[tc_lid] = r_lo
                          let gid = match dd_pair {
                            Some((gl, gdi)) => gdi[cur_rows[gl]]
                            None => sink.resolve_gid(cur_rows)
                          }
                          if gid >= 0 {
                            sink.sum0[gid] += acc
                            sink.cnt0[gid] += mc
                          }
                        }
                      }
                      None => {
                        let mut gid = -1
                        for r in r_lo..<r_hi {
                          if eval_int_cmp(tc_iop, tc_idata[r], tc_irhs) {
                            cur_rows[tc_lid] = r
                            if gid < 0 {
                              gid = match dd_pair {
                                Some((gl, gdi)) => gdi[cur_rows[gl]]
                                None => sink.resolve_gid(cur_rows)
                              }
                              if gid < 0 {
                                break
                              }
                            }
                            sink.update_aggs_at_gid(gid, cur_rows)
                          }
                        }
                      }
                    }
                  }
                }
              }
            }
          }
          si -= 1
          mode = 1
          continue
        }

        let st = steps[si]
        if st.is_strict_1to1() {
          if mode == 1 {
            si -= 1
          } else {
            logical_probes += 1
            if eval_1to1_step(st, cur_rows, catalog, stats) {
              si += 1
              mode = 0
            } else {
              si -= 1
              mode = 1
            }
          }
          continue
        }

        match st {
          LHashLookup(
            is_left_join=false,
            key_leaf~,
            key_data~,
            key_valid~,
            key_nulls~,
            lookup=DirChain(
              base_k~,
              min_k~,
              max_k~,
              live_leaves~,
              dir_head~,
              next_eid~,
              entry_rows~,
            ),
            ..
          ) => {
            let m = live_leaves.length()
            if mode == 0 {
              let kr = cur_rows[key_leaf]
              if kr < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, kr)) {
                si -= 1
                mode = 1
                continue
              }
              let kv = key_data[kr]
              let eid = if kv >= min_k && kv <= max_k {
                dir_head[kv - base_k]
              } else {
                -1
              }
              if eid < 0 {
                si -= 1
                mode = 1
                continue
              }
              logical_probes += 1
              cur_p[si] = eid
            }
            let eid = cur_p[si]
            if eid >= 0 {
              let base_off = eid * m
              for j in 0..<m {
                cur_rows[live_leaves[j]] = entry_rows[base_off + j]
              }
              cur_p[si] = next_eid[eid]
              si += 1
              mode = 0
            } else {
              si -= 1
              mode = 1
            }
          }
          LProbeUnclusteredCSR(
            key_leaf~,
            key_data~,
            key_valid~,
            key_nulls~,
            u_leaf~,
            ucsr~,
            ..
          ) as un => {
            if mode == 0 {
              let kr = cur_rows[key_leaf]
              if kr < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, kr)) {
                si -= 1
                mode = 1
                continue
              }
              let min_u = ucsr.min_key.reinterpret_as_uint()
              let span_u = ucsr.max_key.reinterpret_as_uint() - min_u
              let d_u = key_data[kr].reinterpret_as_uint() - min_u
              if d_u > span_u {
                si -= 1
                mode = 1
                continue
              }
              logical_probes += 1
              let d = d_u.reinterpret_as_int()
              let p_lo = ucsr.offsets[d]
              let p_hi = ucsr.offsets[d + 1]
              if p_lo >= p_hi {
                si -= 1
                mode = 1
                continue
              }
              un.touched_runs += 1
              cur_p[si] = p_lo
              end_p[si] = p_hi
            }
            let rids = ucsr.row_ids
            let us0 = u_leaf.s0
            let ue0 = u_leaf.e0
            let no_p = u_leaf.preds.is_empty()
            let mut p = cur_p[si]
            let phi = end_p[si]
            let mut found = false
            while p < phi {
              let ur = rids[p]
              p += 1
              if ur >= ue0 {
                p = phi
                break
              }
              if ur >= us0 &&
                (no_p || eval_bound_preds_row(u_leaf, ur, catalog, stats)) {
                cur_rows[u_leaf.leaf_id] = ur
                cur_p[si] = p
                found = true
                break
              }
            }
            if found {
              si += 1
              mode = 0
            } else {
              si -= 1
              mode = 1
            }
          }
          LProbeCSR(
            key_leaf~,
            key_data~,
            key_valid~,
            key_nulls~,
            csr_leaf~,
            csr~,
            ..
          ) as cn => {
            if mode == 0 {
              let kr = cur_rows[key_leaf]
              if kr < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, kr)) {
                si -= 1
                mode = 1
                continue
              }
              let min_u = csr.min_key.reinterpret_as_uint()
              let span_u = csr.max_key.reinterpret_as_uint() - min_u
              let d_u = key_data[kr].reinterpret_as_uint() - min_u
              if d_u > span_u {
                si -= 1
                mode = 1
                continue
              }
              logical_probes += 1
              let kd = d_u.reinterpret_as_int()
              let mut r_lo = csr.offsets[kd]
              let mut r_hi = csr.offsets[kd + 1]
              if r_lo < csr_leaf.s0 {
                r_lo = csr_leaf.s0
              }
              if r_hi > csr_leaf.e0 {
                r_hi = csr_leaf.e0
              }
              if r_lo >= r_hi {
                si -= 1
                mode = 1
                continue
              }
              cn.touched_runs += 1
              cur_p[si] = r_lo
              end_p[si] = r_hi
            }
            let no_p = csr_leaf.preds.is_empty()
            let mut r = cur_p[si]
            let rhi = end_p[si]
            let mut found = false
            while r < rhi {
              let cr = r
              r += 1
              if no_p || eval_bound_preds_row(csr_leaf, cr, catalog, stats) {
                cur_rows[csr_leaf.leaf_id] = cr
                cur_p[si] = r
                found = true
                break
              }
            }
            if found {
              si += 1
              mode = 0
            } else {
              si -= 1
              mode = 1
            }
          }
          _ => {
            si -= 1
            mode = 1
          }
        }
      }
      if sink.stopped {
        break
      }
    }
    base += 64
  }

  if logical_probes > 0 {
    stats.logical_hash_probes += logical_probes
  }
  if tc_touched > 0 {
    match steps[trail_idx] {
      LProbeCSR(..) as cn => cn.touched_runs += tc_touched
      _ => ()
    }
  }
  flush_linear_csr_stats(steps, stats)
  true
}

///|
fn exec_root_linear_into_sink(
  dleaf : HLeafBound,
  kh : HKeyRangeFilter?,
  steps : Array[HLinearStep],
  agg_live_mask : UInt64,
  g_base0 : Int32,
  g_base1 : Int32,
  nleaves : Int32,
  sink : HolisticAggSink,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
  cpreds : FixedArray[FixedArray[CPred]]?,
) -> Unit raise @types.SqlOptError {
  if dleaf.always_false || dleaf.s0 >= dleaf.e0 {
    return
  }
  let nsteps = steps.length()
  let cur_rows = FixedArray::make(nleaves, -1)

  // Fast Path 0: single-table scan -> agg
  if nsteps == 0 {
    exec_0step_scan_into_sink(dleaf, kh, cur_rows, sink, catalog, stats)
    return
  }

  // O8 Compiled Pipeline: flat `#valtype` steps + flat preds
  match cpreds {
    Some(cp) =>
      if exec_compiled_pipeline_into_sink(
          dleaf, kh, steps, cp, agg_live_mask, g_base0, g_base1, cur_rows, sink,
          catalog, stats,
        ) {
        return
      }
    None => ()
  }

  // Fast Path PK: iterative zero-recursion LProbePK chain (optionally ending in LProbeCSR)
  if exec_pk_pipeline_into_sink(
      dleaf, kh, steps, agg_live_mask, g_base0, g_base1, cur_rows, sink, catalog,
      stats,
    ) {
    return
  }

  // Fast Path StaticIndex: iterative zero-recursion multi-hop PK/UCSR/CSR/SemiAnti pipeline
  if exec_static_index_pipeline_into_sink(
      dleaf, kh, steps, agg_live_mask, g_base0, g_base1, cur_rows, sink, catalog,
      stats,
    ) {
    return
  }

  // Fast Path 1: 1-step strict 1-to-1 / Left-Join / CSR (`Q03`, `Q04`, `Q05`, `Q06`, `Q10`)
  if nsteps == 1 {
    match steps[0] {
      LHashLookup(
        is_left_join=false,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        lookup=DirFilter(base_k~, min_k~, max_k~, max_mult=1, dir_mult~),
        ..
      ) => {
        exec_1step_dir_into_sink(
          dleaf,
          kh,
          key_leaf,
          key_data,
          key_valid,
          key_nulls,
          base_k,
          min_k,
          max_k,
          0,
          dir_mult,
          -1,
          [],
          cur_rows,
          sink,
          catalog,
          stats,
        )
        return
      }
      LHashLookup(
        is_left_join=false,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        lookup=DirMap1(base_k~, min_k~, max_k~, live_leaf~, dir_row~),
        ..
      ) => {
        exec_1step_dir_into_sink(
          dleaf,
          kh,
          key_leaf,
          key_data,
          key_valid,
          key_nulls,
          base_k,
          min_k,
          max_k,
          1,
          dir_row,
          live_leaf,
          [],
          cur_rows,
          sink,
          catalog,
          stats,
        )
        return
      }
      LHashLookup(
        is_left_join=true,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        lookup=DirFilter(base_k~, min_k~, max_k~, dir_mult~, ..),
        right_all_leaves~,
      ) => {
        // Collapsed `LEFT JOIN` (`Q06`: `c LEFT JOIN o`, right side only has non-null `COUNT(col)`!)
        let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
        let d_lid = dleaf.leaf_id
        let syns = dleaf.ct.synopses
        let nfp = dleaf.preds.length()
        let d_pred_tag = if nfp == 0 {
          0
        } else if nfp == 1 {
          match dleaf.preds[0] {
            BPIntConst(has_nulls=false, ..) => 1
            _ => 2
          }
        } else {
          2
        }
        let blk_sel : FixedArray[Int32] = if d_pred_tag == 2 {
          FixedArray::make(64, 0)
        } else {
          []
        }
        let mut p_int_data : FixedArray[Int32] = []
        let mut p_int_op : @sql.BinOp = Eq
        let mut p_int_rhs = 0
        if d_pred_tag == 1 {
          match dleaf.preds[0] {
            BPIntConst(data~, op~, rhs~, ..) => {
              p_int_data = data
              p_int_op = op
              p_int_rhs = rhs
            }
            _ => ()
          }
        }
        let is_cnt_cnt = sink.aggs.length() == 2 &&
          sink.aggs[0] is HACountStar &&
          (match sink.aggs[1] {
            HACountCol(leaf_id=rl, col_vec=rcv, ..) =>
              leaf_in_array(rl, right_all_leaves) && !col_vec_has_nulls(rcv)
            _ => false
          })
        let dd_pair : (Int32, FixedArray[Int32])? = match sink.gmode {
          GStrDictDirect(leaf_id=gl, dict_ids=gdi, needs_seen=false, ..) =>
            Some((gl, gdi))
          _ => None
        }
        let fast_cnt_cnt : FixedArray[Int32]? = if is_cnt_cnt &&
          key_leaf == d_lid &&
          !key_nulls {
          match dd_pair {
            Some((gl, gdi)) if gl == d_lid => Some(gdi)
            _ => None
          }
        } else {
          None
        }
        let mut step_probed = 0
        let mut base = s0 >> 6 << 6
        while base < e0 && !sink.stopped {
          let mut all_pass = false
          let cnt = if d_pred_tag == 2 {
            fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
          } else {
            let w = base >> 6
            if !check_word_kr_bound(kh, syns, w) {
              base += 64
              continue
            }
            if d_pred_tag == 0 {
              all_pass = true
            } else {
              let z = check_bound_pred_synopsis(dleaf.preds[0], syns, w)
              if z < 0 {
                base += 64
                continue
              }
              all_pass = z > 0
            }
            stats.rows_scanned += 1
            stats.logical_rows_scanned += (if e0 < base + 64 {
                e0
              } else {
                base + 64
              }) -
              (if s0 > base { s0 } else { base })
            -1
          }
          let b_lo = if s0 > base { s0 } else { base }
          let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
          let iter_n = if d_pred_tag == 2 { cnt } else { b_hi - b_lo }
          match fast_cnt_cnt {
            Some(gdi) =>
              for i in 0..<iter_n {
                let dr = if d_pred_tag == 2 { blk_sel[i] } else { b_lo + i }
                if d_pred_tag == 1 &&
                  !all_pass &&
                  !eval_int_cmp(p_int_op, p_int_data[dr], p_int_rhs) {
                  continue
                }
                step_probed += 1
                let gid = gdi[dr]
                let kv = key_data[dr]
                let mult = if kv >= min_k && kv <= max_k {
                  dir_mult[kv - base_k]
                } else {
                  0
                }
                if mult > 0 {
                  sink.cnt0[gid] += mult
                  sink.cnt1[gid] += mult
                } else {
                  sink.cnt0[gid] += 1
                }
              }
            None =>
              for i in 0..<iter_n {
                let dr = if d_pred_tag == 2 { blk_sel[i] } else { b_lo + i }
                if d_pred_tag == 1 &&
                  !all_pass &&
                  !eval_int_cmp(p_int_op, p_int_data[dr], p_int_rhs) {
                  continue
                }
                step_probed += 1
                cur_rows[d_lid] = dr
                let gid = match dd_pair {
                  Some((gl, gdi)) => gdi[cur_rows[gl]]
                  None => sink.resolve_gid(cur_rows)
                }
                if gid < 0 {
                  break
                }
                let kr = cur_rows[key_leaf]
                let mult = if kr >= 0 &&
                  (!key_nulls || @types.bitmap_is_valid(key_valid, kr)) {
                  let kv = key_data[kr]
                  if kv >= min_k && kv <= max_k {
                    dir_mult[kv - base_k]
                  } else {
                    0
                  }
                } else {
                  0
                }
                if is_cnt_cnt {
                  if mult > 0 {
                    sink.cnt0[gid] += mult
                    sink.cnt1[gid] += mult
                  } else {
                    sink.cnt0[gid] += 1
                  }
                } else if mult > 0 {
                  for a in 0..<sink.aggs.length() {
                    match sink.aggs[a] {
                      HACountStar => sink.cnts[a][gid] += mult
                      HACountCol(leaf_id=rl, ..) if leaf_in_array(
                          rl, right_all_leaves,
                        ) => sink.cnts[a][gid] += mult
                      HACountCol(leaf_id=ll, col_vec=lcv, leaf_null=ln) => {
                        let rr = cur_rows[ll]
                        if (!ln || rr >= 0) && lcv.is_valid(rr) {
                          sink.cnts[a][gid] += mult
                        }
                      }
                      HASum(fe~, nonnull=true, ..) | HAAvg(fe~, nonnull=true) => {
                        sink.sums[a][gid] += eval_hnum_nonnull(fe, cur_rows) *
                          mult.to_double()
                        sink.cnts[a][gid] += mult
                      }
                      _ =>
                        for _ in 0..<mult {
                          sink.update_one_agg(a, gid, cur_rows)
                        }
                    }
                  }
                } else {
                  for rl in right_all_leaves {
                    cur_rows[rl] = -1
                  }
                  sink.update_aggs_at_gid(gid, cur_rows)
                }
              }
          }
          base += 64
        }
        if step_probed > 0 {
          stats.hash_probes += @types.valid_word_count(step_probed)
          stats.logical_hash_probes += step_probed
        }
        return
      }
      LSemiAntiBits(
        is_anti~,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        base_k~,
        min_k~,
        max_k~,
        has_any=true,
        kbits~,
      ) => {
        exec_1step_dir_into_sink(
          dleaf,
          kh,
          key_leaf,
          key_data,
          key_valid,
          key_nulls,
          base_k,
          min_k,
          max_k,
          if is_anti {
            3
          } else {
            2
          },
          [],
          -1,
          kbits,
          cur_rows,
          sink,
          catalog,
          stats,
        )
        return
      }
      LSemiAntiOffsets(
        is_anti~,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        min_key~,
        max_key~,
        offsets~,
        ..
      ) => {
        exec_1step_semi_offsets_into_sink(
          dleaf, kh, is_anti, key_leaf, key_data, key_valid, key_nulls, min_key,
          max_key, offsets, cur_rows, sink, catalog, stats,
        )
        return
      }
      LSemiAntiUnclusteredCSR(
        is_anti~,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        u_leaf~,
        ucsr~,
        col_cmp~,
        ..
      ) => {
        exec_1step_semi_ucsr_into_sink(
          dleaf, kh, is_anti, key_leaf, key_data, key_valid, key_nulls, u_leaf, ucsr,
          col_cmp, cur_rows, sink, catalog, stats,
        )
        return
      }
      LSemiAntiCSR(
        is_anti~,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        csr_leaf~,
        csr~,
        col_cmp~,
        ..
      ) as sa => {
        let mut step_probed = 0
        let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
        let cs_min = csr.min_key
        let cs_max = csr.max_key
        let cs_off = csr.offsets
        let cs_s0 = csr_leaf.s0
        let cs_e0 = csr_leaf.e0
        let cs_ok = !csr_leaf.always_false && cs_s0 < cs_e0
        let no_preds = csr_leaf.preds.is_empty()
        let fast_k = key_leaf == dleaf.leaf_id && !key_nulls
        let mut d_range_ok = false
        let mut dr_range_mode = 0
        let mut dr_data : FixedArray[Int32] = []
        let mut dr_op1 : @sql.BinOp = Eq
        let mut dr_r1 = 0
        let mut dr_op2 : @sql.BinOp = Eq
        let mut dr_r2 = 0
        if dleaf.preds.length() == 2 {
          match (dleaf.preds[0], dleaf.preds[1]) {
            (
              BPIntConst(
                data=d1,
                has_nulls=false,
                base_col=bc1,
                op=op1,
                rhs=r1,
                ..
              ),
              BPIntConst(has_nulls=false, base_col=bc2, op=op2, rhs=r2, ..),
            ) if bc1 == bc2 => {
              d_range_ok = true
              dr_data = d1
              dr_op1 = op1
              dr_r1 = r1
              dr_op2 = op2
              dr_r2 = r2
              dr_range_mode = match (op1, op2) {
                (Ge, Le) => 1
                (Gt, Lt) => 2
                (Ge, Lt) => 3
                (Gt, Le) => 4
                _ => 0
              }
            }
            _ => ()
          }
        }
        let blk_sel : FixedArray[Int32] = if d_range_ok {
          []
        } else {
          FixedArray::make(64, 0)
        }
        let mut cop_code = 0
        let mut cop_ldata : FixedArray[Int32] = []
        let mut cop_rdata : FixedArray[Int32] = []
        match col_cmp {
          Some((dl, cop, dr_col)) => {
            cop_ldata = dl
            cop_rdata = dr_col
            cop_code = match cop {
              Gt => 1
              Lt => 2
              Ge => 3
              Le => 4
              Eq => 5
              Ne => 6
              _ => 0
            }
          }
          None => ()
        }
        let dd_cnt : FixedArray[Int32]? = if sink.aggs.length() == 1 &&
          sink.aggs[0] is HACountStar {
          match sink.gmode {
            GStrDictDirect(leaf_id=gl, dict_ids=gdi, needs_seen=false, ..) if gl ==
              dleaf.leaf_id => Some(gdi)
            _ => None
          }
        } else {
          None
        }
        let mut base = s0 >> 6 << 6
        while base < e0 && !sink.stopped {
          let mut all_pass = false
          let cnt = if d_range_ok {
            let w = base >> 6
            let z0 = check_bound_pred_synopsis(
              dleaf.preds[0],
              dleaf.ct.synopses,
              w,
            )
            if z0 < 0 {
              base += 64
              continue
            }
            let z1 = check_bound_pred_synopsis(
              dleaf.preds[1],
              dleaf.ct.synopses,
              w,
            )
            if z1 < 0 {
              base += 64
              continue
            }
            all_pass = z0 > 0 && z1 > 0
            stats.rows_scanned += 1
            let b_lo0 = if s0 > base { s0 } else { base }
            let b_hi0 = if e0 < base + 64 { e0 } else { base + 64 }
            stats.logical_rows_scanned += b_hi0 - b_lo0
            -1
          } else {
            fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
          }
          let b_lo = if s0 > base { s0 } else { base }
          let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
          let iter_n = if d_range_ok { b_hi - b_lo } else { cnt }
          for i in 0..<iter_n {
            let dr = if d_range_ok { b_lo + i } else { blk_sel[i] }
            if d_range_ok && !all_pass {
              let dv = dr_data[dr]
              let pass = if dr_range_mode == 1 {
                dv >= dr_r1 && dv <= dr_r2
              } else if dr_range_mode == 2 {
                dv > dr_r1 && dv < dr_r2
              } else if dr_range_mode == 3 {
                dv >= dr_r1 && dv < dr_r2
              } else if dr_range_mode == 4 {
                dv > dr_r1 && dv <= dr_r2
              } else {
                eval_int_cmp(dr_op1, dv, dr_r1) &&
                eval_int_cmp(dr_op2, dv, dr_r2)
              }
              if !pass {
                continue
              }
            }
            cur_rows[dleaf.leaf_id] = dr
            let kr = if fast_k { dr } else { cur_rows[key_leaf] }
            step_probed += 1
            if kr < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, kr)) {
              if is_anti {
                match dd_cnt {
                  Some(gdi) => sink.cnt0[gdi[dr]] += 1
                  None => sink.push_tuple(cur_rows)
                }
              }
              continue
            }
            let kv = key_data[kr]
            let mut matched = false
            if cs_ok && kv >= cs_min && kv <= cs_max {
              let kd = kv - cs_min
              let mut r_lo = cs_off[kd]
              let mut r_hi = cs_off[kd + 1]
              if r_lo < cs_s0 {
                r_lo = cs_s0
              }
              if r_hi > cs_e0 {
                r_hi = cs_e0
              }
              if r_lo < r_hi {
                sa.touched_runs += 1
                if no_preds {
                  matched = true
                } else if cop_code != 0 {
                  for cr_idx in r_lo..<r_hi {
                    let lv = cop_ldata[cr_idx]
                    let rv = cop_rdata[cr_idx]
                    let pass = if cop_code == 1 {
                      lv > rv
                    } else if cop_code == 2 {
                      lv < rv
                    } else if cop_code == 3 {
                      lv >= rv
                    } else if cop_code == 4 {
                      lv <= rv
                    } else if cop_code == 5 {
                      lv == rv
                    } else {
                      lv != rv
                    }
                    if pass {
                      matched = true
                      break
                    }
                  }
                } else {
                  match col_cmp {
                    Some((dl, cop, dr_col)) =>
                      for cr_idx in r_lo..<r_hi {
                        if eval_int_cmp(cop, dl[cr_idx], dr_col[cr_idx]) {
                          matched = true
                          break
                        }
                      }
                    None =>
                      for cr_idx in r_lo..<r_hi {
                        if eval_bound_preds_row(
                            csr_leaf, cr_idx, catalog, stats,
                          ) {
                          matched = true
                          break
                        }
                      }
                  }
                }
              }
            }
            if matched != is_anti {
              match dd_cnt {
                Some(gdi) => sink.cnt0[gdi[dr]] += 1
                None => {
                  sink.push_tuple(cur_rows)
                  if sink.stopped {
                    break
                  }
                }
              }
            }
          }
          base += 64
        }
        if step_probed > 0 {
          stats.logical_hash_probes += step_probed
        }
        flush_linear_csr_stats(steps, stats)
        return
      }
      LHashLookup(
        is_left_join=true,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        lookup=DirChain(
          base_k~,
          min_k~,
          max_k~,
          live_leaves~,
          dir_head~,
          next_eid~,
          entry_rows~,
        ),
        right_all_leaves~,
      ) => {
        let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
        let blk_sel = FixedArray::make(64, 0)
        let m = live_leaves.length()
        let hoist_g = match sink.gmode {
          GScalar | GUniqueDirect1(..) | GUniqueDirect2(..) => true
          GStrDictDirect(leaf_id~, ..)
          | GStrDict1(leaf_id~, ..)
          | GStreamInt1(leaf_id~, ..)
          | GHashInt1(leaf_id~, ..) => leaf_id == dleaf.leaf_id
          GHashInt2(leaf0~, leaf1~, ..) | GHash2(leaf0~, leaf1~, ..) =>
            leaf0 == dleaf.leaf_id && leaf1 == dleaf.leaf_id
        }
        let mut step_probed = 0
        let mut base = s0 >> 6 << 6
        while base < e0 && !sink.stopped {
          let cnt = fill_blk_sel(
            dleaf, kh, base, s0, e0, blk_sel, catalog, stats,
          )
          step_probed += cnt
          for i in 0..<cnt {
            cur_rows[dleaf.leaf_id] = blk_sel[i]
            let kr = cur_rows[key_leaf]
            let ok = kr >= 0 &&
              (!key_nulls || @types.bitmap_is_valid(key_valid, kr))
            let mut eid = if ok {
              let kv = key_data[kr]
              if kv >= min_k && kv <= max_k {
                dir_head[kv - base_k]
              } else {
                -1
              }
            } else {
              -1
            }
            if hoist_g {
              let gid = sink.resolve_gid(cur_rows)
              if gid < 0 {
                break
              }
              if eid >= 0 {
                while eid >= 0 {
                  let base_off = eid * m
                  for j in 0..<m {
                    cur_rows[live_leaves[j]] = entry_rows[base_off + j]
                  }
                  sink.update_aggs_at_gid(gid, cur_rows)
                  eid = @verified.hash_chain_step_terminates(
                    eid,
                    next_eid,
                    next_eid.length(),
                  )
                }
              } else {
                for rl in right_all_leaves {
                  cur_rows[rl] = -1
                }
                sink.update_aggs_at_gid(gid, cur_rows)
              }
            } else if eid >= 0 {
              while eid >= 0 {
                let base_off = eid * m
                for j in 0..<m {
                  cur_rows[live_leaves[j]] = entry_rows[base_off + j]
                }
                sink.push_tuple(cur_rows)
                if sink.stopped {
                  break
                }
                eid = @verified.hash_chain_step_terminates(
                  eid,
                  next_eid,
                  next_eid.length(),
                )
              }
            } else {
              for rl in right_all_leaves {
                cur_rows[rl] = -1
              }
              sink.push_tuple(cur_rows)
            }
          }
          base += 64
        }
        if step_probed > 0 {
          stats.hash_probes += @types.valid_word_count(step_probed)
          stats.logical_hash_probes += step_probed
        }
        return
      }
      LProbeCSR(
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        csr_leaf~,
        csr~,
        ..
      ) as cn => {
        if csr_leaf.always_false || csr_leaf.s0 >= csr_leaf.e0 {
          return
        }
        let hoist = sink.group_hoistable_over_csr(
          csr_leaf.leaf_id,
          csr.col_idx,
          g_base0,
          g_base1,
        )
        let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
        let d_no_preds = dleaf.preds.is_empty()
        let blk_sel : FixedArray[Int32] = if d_no_preds {
          []
        } else {
          FixedArray::make(64, 0)
        }
        let cs_min = csr.min_key
        let cs_max = csr.max_key
        let cs_off = csr.offsets
        let cs_s0 = csr_leaf.s0
        let cs_e0 = csr_leaf.e0
        let no_preds = csr_leaf.preds.is_empty()
        let csr_dead = ((agg_live_mask >> csr_leaf.leaf_id) & 1UL) == 0UL
        let csr_cnt_fsum : FixedArray[Double]? = if sink.aggs.length() == 2 &&
          sink.aggs[0] is HACountStar {
          match sink.aggs[1] {
            HASum(fe=HFloatCol(leaf_id=fl, data=fdata, ..), nonnull=true, ..) if fl ==
              csr_leaf.leaf_id => Some(fdata)
            _ => None
          }
        } else {
          None
        }
        let mut step_probed = 0
        let mut base = s0 >> 6 << 6
        while base < e0 && !sink.stopped {
          let cnt = if d_no_preds {
            let w = base >> 6
            if !check_word_kr_bound(kh, dleaf.ct.synopses, w) {
              base += 64
              continue
            }
            stats.rows_scanned += 1
            stats.logical_rows_scanned += (if e0 < base + 64 {
                e0
              } else {
                base + 64
              }) -
              (if s0 > base { s0 } else { base })
            -1
          } else {
            fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
          }
          let b_lo = if s0 > base { s0 } else { base }
          let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
          let iter_n = if d_no_preds { b_hi - b_lo } else { cnt }
          for i in 0..<iter_n {
            cur_rows[dleaf.leaf_id] = if d_no_preds {
              b_lo + i
            } else {
              blk_sel[i]
            }
            step_probed += 1
            let kr = cur_rows[key_leaf]
            if kr < 0 || (key_nulls && !@types.bitmap_is_valid(key_valid, kr)) {
              continue
            }
            let kv = key_data[kr]
            if kv < cs_min || kv > cs_max {
              continue
            }
            let kd = kv - cs_min
            let r_lo = if cs_off[kd] < cs_s0 { cs_s0 } else { cs_off[kd] }
            let r_len = @verified.csr_probe_run_len(
              cs_off[kd],
              cs_off[kd + 1],
              cs_s0,
              cs_e0,
              csr_leaf.ct.nrows,
            )
            if r_len <= 0 {
              continue
            }
            let r_hi = r_lo + r_len
            cn.touched_runs += 1
            if hoist {
              if no_preds {
                cur_rows[csr_leaf.leaf_id] = r_lo
                let gid = sink.resolve_gid(cur_rows)
                if gid < 0 {
                  break
                }
                if csr_dead {
                  sink.add_mult_at_gid(gid, r_hi - r_lo, cur_rows)
                } else {
                  match csr_cnt_fsum {
                    Some(fdata) => {
                      let mut acc = 0.0
                      for r in r_lo..<r_hi {
                        acc += fdata[r]
                      }
                      let rc = r_hi - r_lo
                      sink.cnt0[gid] += rc
                      sink.sum1[gid] += acc
                      sink.cnt1[gid] += rc
                    }
                    None => {
                      sink.update_aggs_at_gid(gid, cur_rows)
                      for r in (r_lo + 1)..<r_hi {
                        cur_rows[csr_leaf.leaf_id] = r
                        sink.update_aggs_at_gid(gid, cur_rows)
                      }
                    }
                  }
                }
              } else {
                let mut gid = -1
                for r in r_lo..<r_hi {
                  if eval_bound_preds_row(csr_leaf, r, catalog, stats) {
                    cur_rows[csr_leaf.leaf_id] = r
                    if gid < 0 {
                      gid = sink.resolve_gid(cur_rows)
                      if gid < 0 {
                        break
                      }
                    }
                    sink.update_aggs_at_gid(gid, cur_rows)
                  }
                }
                if sink.stopped {
                  break
                }
              }
            } else {
              for r in r_lo..<r_hi {
                if no_preds || eval_bound_preds_row(csr_leaf, r, catalog, stats) {
                  cur_rows[csr_leaf.leaf_id] = r
                  sink.push_tuple(cur_rows)
                  if sink.stopped {
                    break
                  }
                }
              }
            }
          }
          base += 64
        }
        if step_probed > 0 {
          stats.logical_hash_probes += step_probed
        }
        flush_linear_csr_stats(steps, stats)
        return
      }
      _ => ()
    }
  }

  // Fast Path 2: Unpacked 2-step & 3-step pipelines ending in `LProbeCSR`
  // Handles BOTH hoistable AND non-hoistable `LHashLookup` + `LProbeCSR` pipelines!
  if (nsteps == 2 || nsteps == 3) && steps[nsteps - 1] is LProbeCSR(..) {
    let (ok0, kl0, kd0, kv0, kn0, bk0, mn0, mx0, is_map0, live0, arr0) = match
      steps[0] {
      LHashLookup(
        is_left_join=false,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        lookup=DirFilter(base_k~, min_k~, max_k~, max_mult=1, dir_mult~),
        ..
      ) =>
        (
          true, key_leaf, key_data, key_valid, key_nulls, base_k, min_k, max_k, false,
          -1, dir_mult,
        )
      LHashLookup(
        is_left_join=false,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        lookup=DirMap1(base_k~, min_k~, max_k~, live_leaf~, dir_row~),
        ..
      ) =>
        (
          true, key_leaf, key_data, key_valid, key_nulls, base_k, min_k, max_k, true,
          live_leaf, dir_row,
        )
      _ => (false, 0, [], [], false, 0, 0, -1, false, -1, [])
    }
    let (ok1, kl1, kd1, kv1, kn1, bk1, mn1, mx1, is_map1, live1, arr1) : (
      Bool,
      Int32,
      FixedArray[Int32],
      FixedArray[UInt64],
      Bool,
      Int32,
      Int32,
      Int32,
      Bool,
      Int32,
      FixedArray[Int32],
    ) = if nsteps == 2 {
      (true, 0, [], [], false, 0, 0, -1, false, -1, [])
    } else {
      match steps[1] {
        LHashLookup(
          is_left_join=false,
          key_leaf~,
          key_data~,
          key_valid~,
          key_nulls~,
          lookup=DirFilter(base_k~, min_k~, max_k~, max_mult=1, dir_mult~),
          ..
        ) =>
          (
            true, key_leaf, key_data, key_valid, key_nulls, base_k, min_k, max_k,
            false, -1, dir_mult,
          )
        LHashLookup(
          is_left_join=false,
          key_leaf~,
          key_data~,
          key_valid~,
          key_nulls~,
          lookup=DirMap1(base_k~, min_k~, max_k~, live_leaf~, dir_row~),
          ..
        ) =>
          (
            true, key_leaf, key_data, key_valid, key_nulls, base_k, min_k, max_k,
            true, live_leaf, dir_row,
          )
        _ => (false, 0, [], [], false, 0, 0, -1, false, -1, [])
      }
    }
    if ok0 && ok1 {
      match steps[nsteps - 1] {
        LProbeCSR(
          key_leaf~,
          key_data~,
          key_valid~,
          key_nulls~,
          csr_leaf~,
          csr~,
          ..
        ) as cn => {
          if csr_leaf.always_false || csr_leaf.s0 >= csr_leaf.e0 {
            flush_linear_csr_stats(steps, stats)
            return
          }
          let hoist = sink.group_hoistable_over_csr(
            csr_leaf.leaf_id,
            csr.col_idx,
            g_base0,
            g_base1,
          )
          let csr_dead = ((agg_live_mask >> csr_leaf.leaf_id) & 1UL) == 0UL
          let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
          let cs_min = csr.min_key
          let cs_max = csr.max_key
          let cs_off = csr.offsets
          let cs_s0 = csr_leaf.s0
          let cs_e0 = csr_leaf.e0
          let no_preds = csr_leaf.preds.is_empty()
          let d_lid = dleaf.leaf_id
          let syns = dleaf.ct.synopses
          let nfp = dleaf.preds.length()
          let d_pred_tag = if nfp == 0 {
            0
          } else if nfp == 1 {
            match dleaf.preds[0] {
              BPStrEq(has_nulls=false, ..) => 1
              BPIntConst(has_nulls=false, ..) => 2
              _ => 3
            }
          } else if nfp == 2 {
            match (dleaf.preds[0], dleaf.preds[1]) {
              (
                BPIntConst(has_nulls=false, base_col=bc1, ..),
                BPIntConst(has_nulls=false, base_col=bc2, ..),
              ) if bc1 == bc2 => 4
              _ => 3
            }
          } else {
            3
          }
          let mut p_str_dids : FixedArray[Int32] = []
          let mut p_str_did = 0
          let mut p_int_data : FixedArray[Int32] = []
          let mut p_int_op0 : @sql.BinOp = Eq
          let mut p_int_rhs0 = 0
          let mut p_int_op1 : @sql.BinOp = Eq
          let mut p_int_rhs1 = 0
          if d_pred_tag == 1 {
            match dleaf.preds[0] {
              BPStrEq(dict_ids~, dict_id~, ..) => {
                p_str_dids = dict_ids
                p_str_did = dict_id
              }
              _ => ()
            }
          } else if d_pred_tag == 2 {
            match dleaf.preds[0] {
              BPIntConst(data~, op~, rhs~, ..) => {
                p_int_data = data
                p_int_op0 = op
                p_int_rhs0 = rhs
              }
              _ => ()
            }
          } else if d_pred_tag == 4 {
            match (dleaf.preds[0], dleaf.preds[1]) {
              (
                BPIntConst(data=d1, op=op1, rhs=r1, ..),
                BPIntConst(op=op2, rhs=r2, ..),
              ) => {
                p_int_data = d1
                p_int_op0 = op1
                p_int_rhs0 = r1
                p_int_op1 = op2
                p_int_rhs1 = r2
              }
              _ => ()
            }
          }
          let single_int_cmp : (FixedArray[Int32], @sql.BinOp, Int32)? = if csr_leaf.preds.length() ==
            1 {
            match csr_leaf.preds[0] {
              BPIntConst(data=pda, has_nulls=false, op=pop, rhs=prhs, ..) =>
                Some((pda, pop, prhs))
              _ => None
            }
          } else {
            None
          }
          let csr_bilinear : (
            FixedArray[Double],
            Double,
            Double,
            FixedArray[Double],
          )? = if sink.aggs.length() == 1 {
            extract_leaf_bilinear_fsum(sink.aggs[0], csr_leaf.leaf_id)
          } else {
            None
          }
          let d_bilinear : (
            FixedArray[Double],
            Double,
            Double,
            FixedArray[Double],
          )? = if sink.aggs.length() == 1 {
            extract_leaf_bilinear_fsum(sink.aggs[0], d_lid)
          } else {
            None
          }
          let direct_dict_pair : (Int32, FixedArray[Int32])? = match
            sink.gmode {
            GStrDictDirect(leaf_id=gl, dict_ids=gdi, needs_seen=false, ..) =>
              Some((gl, gdi))
            _ => None
          }
          let dd_cnt_sum : (Int32, FixedArray[Int32], HNumExpr)? = match
            direct_dict_pair {
            Some((gl, gdi)) if sink.aggs.length() == 2 &&
              sink.aggs[0] is HACountStar =>
              match sink.aggs[1] {
                HASum(fe~, nonnull=true, ..) => Some((gl, gdi, fe))
                _ => None
              }
            _ => None
          }
          let has_step1 = nsteps == 3
          let fast_d = kl0 == d_lid &&
            !kn0 &&
            (!has_step1 || (kl1 == d_lid && !kn1)) &&
            key_leaf == d_lid &&
            !key_nulls
          let blk_sel : FixedArray[Int32] = if d_pred_tag == 3 {
            FixedArray::make(64, 0)
          } else {
            []
          }
          let mut step_probed = 0
          let mut step1_probed = 0
          let mut csr_probed = 0
          let mut base = s0 >> 6 << 6
          while base < e0 && !sink.stopped {
            let mut all_pass = false
            let cnt = if d_pred_tag == 3 {
              fill_blk_sel(dleaf, kh, base, s0, e0, blk_sel, catalog, stats)
            } else {
              let w = base >> 6
              if !check_word_kr_bound(kh, syns, w) {
                base += 64
                continue
              }
              if d_pred_tag == 0 {
                all_pass = true
              } else if d_pred_tag == 4 {
                let z0 = check_bound_pred_synopsis(dleaf.preds[0], syns, w)
                if z0 < 0 {
                  base += 64
                  continue
                }
                let z1 = check_bound_pred_synopsis(dleaf.preds[1], syns, w)
                if z1 < 0 {
                  base += 64
                  continue
                }
                all_pass = z0 > 0 && z1 > 0
              } else {
                let z = check_bound_pred_synopsis(dleaf.preds[0], syns, w)
                if z < 0 {
                  base += 64
                  continue
                }
                all_pass = z > 0
              }
              stats.rows_scanned += 1
              stats.logical_rows_scanned += (if e0 < base + 64 {
                  e0
                } else {
                  base + 64
                }) -
                (if s0 > base { s0 } else { base })
              -1
            }
            let b_lo = if s0 > base { s0 } else { base }
            let b_hi = if e0 < base + 64 { e0 } else { base + 64 }
            let iter_n = if d_pred_tag == 3 { cnt } else { b_hi - b_lo }
            for i in 0..<iter_n {
              let dr = if d_pred_tag == 3 { blk_sel[i] } else { b_lo + i }
              if d_pred_tag != 3 && !all_pass {
                let ok_p = if d_pred_tag == 1 {
                  p_str_dids[dr] == p_str_did
                } else if d_pred_tag == 2 {
                  eval_int_cmp(p_int_op0, p_int_data[dr], p_int_rhs0)
                } else {
                  let pv = p_int_data[dr]
                  eval_int_cmp(p_int_op0, pv, p_int_rhs0) &&
                  eval_int_cmp(p_int_op1, pv, p_int_rhs1)
                }
                if !ok_p {
                  continue
                }
              }
              let mut r_lo = 0
              let mut r_hi = 0
              step_probed += 1
              if fast_d {
                let v0 = kd0[dr]
                if v0 < mn0 || v0 > mx0 {
                  continue
                }
                let a0 = arr0[v0 - bk0]
                if is_map0 {
                  if a0 < 0 {
                    continue
                  }
                } else if a0 <= 0 {
                  continue
                }
                let mut a1 = -1
                if has_step1 {
                  step1_probed += 1
                  let v1 = kd1[dr]
                  if v1 < mn1 || v1 > mx1 {
                    continue
                  }
                  a1 = arr1[v1 - bk1]
                  if is_map1 {
                    if a1 < 0 {
                      continue
                    }
                  } else if a1 <= 0 {
                    continue
                  }
                }
                let kv = key_data[dr]
                if kv < cs_min || kv > cs_max {
                  continue
                }
                csr_probed += 1
                let kd = kv - cs_min
                r_lo = if cs_off[kd] < cs_s0 { cs_s0 } else { cs_off[kd] }
                let r_len = @verified.csr_probe_run_len(
                  cs_off[kd],
                  cs_off[kd + 1],
                  cs_s0,
                  cs_e0,
                  csr_leaf.ct.nrows,
                )
                if r_len <= 0 {
                  continue
                }
                r_hi = r_lo + r_len
                cur_rows[d_lid] = dr
                if is_map0 {
                  cur_rows[live0] = a0
                }
                if has_step1 && is_map1 {
                  cur_rows[live1] = a1
                }
              } else {
                cur_rows[d_lid] = dr
                let r0 = cur_rows[kl0]
                if r0 < 0 || (kn0 && !@types.bitmap_is_valid(kv0, r0)) {
                  continue
                }
                let v0 = kd0[r0]
                if v0 < mn0 || v0 > mx0 {
                  continue
                }
                let a0 = arr0[v0 - bk0]
                if is_map0 {
                  if a0 < 0 {
                    continue
                  }
                  cur_rows[live0] = a0
                } else if a0 <= 0 {
                  continue
                }
                if has_step1 {
                  step1_probed += 1
                  let r1 = cur_rows[kl1]
                  if r1 < 0 || (kn1 && !@types.bitmap_is_valid(kv1, r1)) {
                    continue
                  }
                  let v1 = kd1[r1]
                  if v1 < mn1 || v1 > mx1 {
                    continue
                  }
                  let a1 = arr1[v1 - bk1]
                  if is_map1 {
                    if a1 < 0 {
                      continue
                    }
                    cur_rows[live1] = a1
                  } else if a1 <= 0 {
                    continue
                  }
                }
                let kr = cur_rows[key_leaf]
                if kr < 0 ||
                  (key_nulls && !@types.bitmap_is_valid(key_valid, kr)) {
                  continue
                }
                let kv = key_data[kr]
                if kv < cs_min || kv > cs_max {
                  continue
                }
                csr_probed += 1
                let kd = kv - cs_min
                r_lo = if cs_off[kd] < cs_s0 { cs_s0 } else { cs_off[kd] }
                let r_len = @verified.csr_probe_run_len(
                  cs_off[kd],
                  cs_off[kd + 1],
                  cs_s0,
                  cs_e0,
                  csr_leaf.ct.nrows,
                )
                if r_len <= 0 {
                  continue
                }
                r_hi = r_lo + r_len
              }
              cn.touched_runs += 1
              if hoist {
                if no_preds {
                  cur_rows[csr_leaf.leaf_id] = r_lo
                  let gid = match direct_dict_pair {
                    Some((gl, gdi)) => gdi[cur_rows[gl]]
                    None => sink.resolve_gid(cur_rows)
                  }
                  if gid < 0 {
                    break
                  }
                  if csr_dead {
                    match d_bilinear {
                      Some((adata, c0, c1, bdata)) => {
                        let m = r_hi - r_lo
                        sink.sum0[gid] += adata[dr] *
                          (c0 + c1 * bdata[dr]) *
                          m.to_double()
                        sink.cnt0[gid] += m
                      }
                      None => sink.add_mult_at_gid(gid, r_hi - r_lo, cur_rows)
                    }
                  } else {
                    match csr_bilinear {
                      Some((adata, c0, c1, bdata)) => {
                        let mut acc = 0.0
                        for r in r_lo..<r_hi {
                          acc += adata[r] * (c0 + c1 * bdata[r])
                        }
                        sink.sum0[gid] += acc
                        sink.cnt0[gid] += r_hi - r_lo
                      }
                      None => {
                        sink.update_aggs_at_gid(gid, cur_rows)
                        for r in (r_lo + 1)..<r_hi {
                          cur_rows[csr_leaf.leaf_id] = r
                          sink.update_aggs_at_gid(gid, cur_rows)
                        }
                      }
                    }
                  }
                } else {
                  let mut gid = -1
                  match single_int_cmp {
                    Some((pda, pop, prhs)) =>
                      match csr_bilinear {
                        Some((adata, c0, c1, bdata)) => {
                          let mut acc = 0.0
                          let mut mcnt = 0
                          let mut first_r = -1
                          for r in r_lo..<r_hi {
                            if eval_int_cmp(pop, pda[r], prhs) {
                              if first_r < 0 {
                                first_r = r
                              }
                              acc += adata[r] * (c0 + c1 * bdata[r])
                              mcnt += 1
                            }
                          }
                          if mcnt > 0 {
                            cur_rows[csr_leaf.leaf_id] = first_r
                            gid = match direct_dict_pair {
                              Some((gl, gdi)) => gdi[cur_rows[gl]]
                              None => sink.resolve_gid(cur_rows)
                            }
                            if gid < 0 {
                              break
                            }
                            sink.sum0[gid] += acc
                            sink.cnt0[gid] += mcnt
                          }
                        }
                        None =>
                          for r in r_lo..<r_hi {
                            if eval_int_cmp(pop, pda[r], prhs) {
                              cur_rows[csr_leaf.leaf_id] = r
                              if gid < 0 {
                                gid = match direct_dict_pair {
                                  Some((gl, gdi)) => gdi[cur_rows[gl]]
                                  None => sink.resolve_gid(cur_rows)
                                }
                                if gid < 0 {
                                  break
                                }
                              }
                              sink.update_aggs_at_gid(gid, cur_rows)
                            }
                          }
                      }
                    None =>
                      for r in r_lo..<r_hi {
                        if eval_bound_preds_row(csr_leaf, r, catalog, stats) {
                          cur_rows[csr_leaf.leaf_id] = r
                          if gid < 0 {
                            gid = match direct_dict_pair {
                              Some((gl, gdi)) => gdi[cur_rows[gl]]
                              None => sink.resolve_gid(cur_rows)
                            }
                            if gid < 0 {
                              break
                            }
                          }
                          sink.update_aggs_at_gid(gid, cur_rows)
                        }
                      }
                  }
                  if sink.stopped {
                    break
                  }
                }
              } else {
                match dd_cnt_sum {
                  Some((gl, gdi, fe)) =>
                    for r in r_lo..<r_hi {
                      if no_preds ||
                        eval_bound_preds_row(csr_leaf, r, catalog, stats) {
                        cur_rows[csr_leaf.leaf_id] = r
                        let did = gdi[cur_rows[gl]]
                        sink.cnt0[did] += 1
                        sink.sum1[did] += eval_hnum_nonnull(fe, cur_rows)
                        sink.cnt1[did] += 1
                      }
                    }
                  None =>
                    for r in r_lo..<r_hi {
                      if no_preds ||
                        eval_bound_preds_row(csr_leaf, r, catalog, stats) {
                        cur_rows[csr_leaf.leaf_id] = r
                        match direct_dict_pair {
                          Some((gl, gdi)) =>
                            sink.update_aggs_at_gid(gdi[cur_rows[gl]], cur_rows)
                          None => {
                            sink.push_tuple(cur_rows)
                            if sink.stopped {
                              break
                            }
                          }
                        }
                      }
                    }
                }
                if sink.stopped {
                  break
                }
              }
            }
            base += 64
          }
          if step_probed > 0 {
            stats.hash_probes += @types.valid_word_count(step_probed)
            stats.logical_hash_probes += step_probed
          }
          if step1_probed > 0 {
            stats.hash_probes += @types.valid_word_count(step1_probed)
            stats.logical_hash_probes += step1_probed
          }
          if csr_probed > 0 {
            stats.logical_hash_probes += csr_probed
          }
          flush_linear_csr_stats(steps, stats)
          return
        }
        _ => ()
      }
    }
  }

  // General fallback step driver (`DirChain`, depth >= 4, etc.):
  exec_general_steps_into_sink(dleaf, kh, steps, cur_rows, sink, catalog, stats)
}

///|
fn csr_order_ok(check : (Int32, Int32)?, leaves : Array[HLeafBound]) -> Bool {
  match check {
    Some((lid, bcol)) =>
      match leaves[lid].ct.csr {
        Some(csr) => csr.col_idx == bcol
        None => false
      }
    None => false
  }
}

///|
fn leaf_has_pk_index(leaf : HLeafBound, base_col : Int32) -> Bool {
  if base_col < 0 || base_col >= leaf.ct.indexes.length() {
    return false
  }
  match leaf.ct.indexes[base_col] {
    DenseIdentityPK(..) | UniqueDirect(..) => true
    _ => false
  }
}

///|
fn node_has_leaf(node : @plan.HJoinNodeIR, target_lid : Int32) -> Bool {
  match node {
    HJLeaf(leaf_id~, ..) => leaf_id == target_lid
    HJJoin(l_leaves~, r_leaves~, ..) =>
      leaf_in_array(target_lid, l_leaves) || leaf_in_array(target_lid, r_leaves)
  }
}

///|
fn can_pk_chain(
  node : @plan.HJoinNodeIR,
  k_leaf : Int32,
  k_base : Int32,
  leaves : Array[HLeafBound],
) -> Bool {
  match node {
    HJLeaf(leaf_id~, ..) =>
      leaf_id == k_leaf && leaf_has_pk_index(leaves[leaf_id], k_base)
    HJJoin(
      kind=Inner,
      left~,
      right~,
      l_key_leaf~,
      l_key_base~,
      r_key_leaf~,
      r_key_base~,
      ..
    ) => {
      if !(leaves[l_key_leaf].ct.cols[l_key_base] is IntCol(..)) ||
        !(leaves[r_key_leaf].ct.cols[r_key_base] is IntCol(..)) {
        return false
      }
      if node_has_leaf(left, k_leaf) {
        can_pk_chain(left, k_leaf, k_base, leaves) &&
        can_pk_chain(right, r_key_leaf, r_key_base, leaves)
      } else if node_has_leaf(right, k_leaf) {
        can_pk_chain(right, k_leaf, k_base, leaves) &&
        can_pk_chain(left, l_key_leaf, l_key_base, leaves)
      } else {
        false
      }
    }
    _ => false
  }
}

///|
fn emit_pk_chain(
  node : @plan.HJoinNodeIR,
  outer_key_leaf : Int32,
  outer_key_base : Int32,
  k_leaf : Int32,
  k_base : Int32,
  leaves : Array[HLeafBound],
  steps : Array[HLinearStep],
) -> Bool {
  match node {
    HJLeaf(leaf_id~, ..) => {
      if leaf_id != k_leaf {
        return false
      }
      let pk_leaf = leaves[leaf_id]
      let (ok_k, kd, kv, kn) = unpack_int_col_vec(
        leaves[outer_key_leaf].ct.cols[outer_key_base],
      )
      if !ok_k || k_base < 0 || k_base >= pk_leaf.ct.indexes.length() {
        return false
      }
      match pk_leaf.ct.indexes[k_base] {
        DenseIdentityPK(min_key~, max_key~) => {
          steps.push(
            LProbePK(
              is_left_join=false,
              key_leaf=outer_key_leaf,
              key_data=kd,
              key_valid=kv,
              key_nulls=kn,
              pk_leaf~,
              min_key~,
              max_key~,
              is_dense_id=true,
              row_of_key=[],
              right_all_leaves=[],
            ),
          )
          true
        }
        UniqueDirect(min_key~, max_key~, row_of_key~) => {
          steps.push(
            LProbePK(
              is_left_join=false,
              key_leaf=outer_key_leaf,
              key_data=kd,
              key_valid=kv,
              key_nulls=kn,
              pk_leaf~,
              min_key~,
              max_key~,
              is_dense_id=false,
              row_of_key~,
              right_all_leaves=[],
            ),
          )
          true
        }
        _ => false
      }
    }
    HJJoin(
      kind=Inner,
      left~,
      right~,
      l_key_leaf~,
      l_key_base~,
      r_key_leaf~,
      r_key_base~,
      ..
    ) =>
      if node_has_leaf(left, k_leaf) {
        emit_pk_chain(
          left, outer_key_leaf, outer_key_base, k_leaf, k_base, leaves, steps,
        ) &&
        emit_pk_chain(
          right, l_key_leaf, l_key_base, r_key_leaf, r_key_base, leaves, steps,
        )
      } else if node_has_leaf(right, k_leaf) {
        emit_pk_chain(
          right, outer_key_leaf, outer_key_base, k_leaf, k_base, leaves, steps,
        ) &&
        emit_pk_chain(
          left, r_key_leaf, r_key_base, l_key_leaf, l_key_base, leaves, steps,
        )
      } else {
        false
      }
    _ => false
  }
}

///|
/// Return `ClusteredCSR` for `(leaf, col_idx)` from EITHER `ct.csr` OR secondary `MultiCSR` in `ct.indexes`.
fn leaf_get_clustered_csr(
  leaf : HLeafBound,
  base_col : Int32,
) -> @types.ClusteredCSR? {
  match leaf.ct.csr {
    Some(csr) if csr.col_idx == base_col => return Some(csr)
    _ => ()
  }
  if base_col >= 0 && base_col < leaf.ct.indexes.length() {
    match leaf.ct.indexes[base_col] {
      MultiCSR(min_key~, max_key~, offsets~) =>
        return Some({ col_idx: base_col, min_key, max_key, offsets, })
      _ => ()
    }
  }
  None
}

///|
/// Cost crossover guard: returns `true` iff driving from `outer_est` and gathering runs from
/// `fk_leaf` via `UnclusteredCSR` beats scanning `fk_leaf` sequentially.
fn ucsr_beats_fact_scan(
  outer_est : Double,
  fk_leaf : HLeafBound,
  fk_base_col : Int32,
  fk_est : Double,
) -> Bool {
  if leaf_has_pk_index(fk_leaf, fk_base_col) {
    return false
  }
  let fk_phys = (fk_leaf.e0 - fk_leaf.s0).to_double()
  if fk_phys <= 0.0 {
    return false
  }
  let (ok_dom, mn, mx) = fk_leaf.ct.peek_fk_csr_domain(fk_base_col)
  if !ok_dom {
    return false
  }
  let dom = (mx.reinterpret_as_uint() - mn.reinterpret_as_uint()).to_double() +
    1.0
  let avg_run = fk_leaf.ct.nrows.to_double() / dom
  let exp_gathers = outer_est * avg_run
  exp_gathers <= fk_phys * 0.42 &&
  outer_est + 1.5 * exp_gathers < 0.5 * fk_phys + fk_est
}

///|
/// Directly linearize `HJoinNodeIR` into `(driving_leaf, key_range_hint, flat_steps)`
/// with zero intermediate `HolisticOp` tree allocations, synthesizing zero-build
/// `LProbePK`, `LProbeCSR`, and lazy `LProbeUnclusteredCSR` pipelines where `ColTable` permits.
fn compile_join_pipeline(
  node : @plan.HJoinNodeIR,
  preserve_order : Bool,
  leaves : Array[HLeafBound],
  steps : Array[HLinearStep],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> (HLeafBound, HKeyRangeFilter?)? raise @types.SqlOptError {
  match node {
    HJLeaf(leaf_id~, ..) => Some((leaves[leaf_id], None))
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
      l_live_leaves~,
      r_live_leaves~,
      r_can_filter_collapse~,
      r_count_only_cols~,
    ) => {
      if !(leaves[l_key_leaf].ct.cols[l_key_base] is IntCol(..)) ||
        !(leaves[r_key_leaf].ct.cols[r_key_base] is IntCol(..)) {
        return None
      }
      if kind == Semi || kind == Anti {
        let is_anti = kind == Anti
        let (dleaf, kh0) = match
          compile_join_pipeline(
            left, preserve_order, leaves, steps, catalog, stats,
          ) {
          Some(x) => x
          None => return None
        }
        let (_, kd, kv, kn) = unpack_int_col_vec(
          leaves[l_key_leaf].ct.cols[l_key_base],
        )
        match right {
          HJLeaf(leaf_id=r_lid, ..) => {
            let r_leaf = leaves[r_lid]
            let r_span = (r_leaf.e0 - r_leaf.s0).to_double()
            match leaf_get_clustered_csr(r_leaf, r_key_base) {
              Some(csr) if l_est <= r_span * 0.75 => {
                let col_cmp : (FixedArray[Int32], @sql.BinOp, FixedArray[Int32])? = if r_leaf.preds.length() ==
                  1 {
                  match r_leaf.preds[0] {
                    BPIntColCmp(
                      ldata~,
                      lnulls=false,
                      rdata~,
                      rnulls=false,
                      op=cop,
                      ..
                    ) => Some((ldata, cop, rdata))
                    _ => None
                  }
                } else {
                  None
                }
                steps.push(
                  LSemiAntiCSR(
                    is_anti~,
                    key_leaf=l_key_leaf,
                    key_data=kd,
                    key_valid=kv,
                    key_nulls=kn,
                    csr_leaf=r_leaf,
                    csr~,
                    col_cmp~,
                    touched_runs=0,
                  ),
                )
                return Some((dleaf, kh0))
              }
              _ => ()
            }
            // Unfiltered full-table Semi/Anti (`Q04`): $O(1)$ zero-scan `offsets[d+1] > offsets[d]`
            if !r_leaf.always_false &&
              r_leaf.preds.is_empty() &&
              r_leaf.s0 == 0 &&
              r_leaf.e0 == r_leaf.ct.nrows &&
              !col_vec_has_nulls(r_leaf.ct.cols[r_key_base]) {
              match r_leaf.ct.ensure_fk_csr(r_key_base) {
                Some(ucsr) => {
                  let mut kh = kh0
                  if kh is None && !is_anti && l_key_leaf == dleaf.leaf_id {
                    kh = Some({
                      base_col: l_key_base,
                      min_k: ucsr.min_key,
                      max_k: ucsr.max_key,
                    })
                  }
                  steps.push(
                    LSemiAntiOffsets(
                      is_anti~,
                      key_leaf=l_key_leaf,
                      key_data=kd,
                      key_valid=kv,
                      key_nulls=kn,
                      min_key=ucsr.min_key,
                      max_key=ucsr.max_key,
                      offsets=ucsr.offsets,
                      touched_runs=0,
                    ),
                  )
                  return Some((dleaf, kh))
                }
                None => ()
              }
            }
            // Selective filtered Semi/Anti (`Q05`): early-exit `UnclusteredCSR` bucket probe
            if r_span > 0.0 && l_est <= r_span * 0.65 {
              match r_leaf.ct.ensure_fk_csr(r_key_base) {
                Some(ucsr) => {
                  let col_cmp : (
                    FixedArray[Int32],
                    @sql.BinOp,
                    FixedArray[Int32],
                  )? = if r_leaf.preds.length() == 1 {
                    match r_leaf.preds[0] {
                      BPIntColCmp(
                        ldata~,
                        lnulls=false,
                        rdata~,
                        rnulls=false,
                        op=cop,
                        ..
                      ) => Some((ldata, cop, rdata))
                      _ => None
                    }
                  } else {
                    None
                  }
                  let mut kh = kh0
                  if kh is None && !is_anti && l_key_leaf == dleaf.leaf_id {
                    kh = Some({
                      base_col: l_key_base,
                      min_k: ucsr.min_key,
                      max_k: ucsr.max_key,
                    })
                  }
                  steps.push(
                    LSemiAntiUnclusteredCSR(
                      is_anti~,
                      key_leaf=l_key_leaf,
                      key_data=kd,
                      key_valid=kv,
                      key_nulls=kn,
                      u_leaf=r_leaf,
                      ucsr~,
                      col_cmp~,
                      touched_runs=0,
                    ),
                  )
                  return Some((dleaf, kh))
                }
                None => ()
              }
            }
          }
          _ => ()
        }
        let (base_k, min_k, max_k, has_any, kbits) = match
          collect_semi_bitset(
            right, r_key_leaf, r_key_base, leaves, catalog, stats,
          ) {
          Some(b) => b
          None => return None
        }
        let mut kh = kh0
        if kh is None && !is_anti && has_any && l_key_leaf == dleaf.leaf_id {
          kh = Some({ base_col: l_key_base, min_k, max_k, })
        }
        steps.push(
          LSemiAntiBits(
            is_anti~,
            key_leaf=l_key_leaf,
            key_data=kd,
            key_valid=kv,
            key_nulls=kn,
            base_k~,
            min_k~,
            max_k~,
            has_any~,
            kbits~,
          ),
        )
        return Some((dleaf, kh))
      }

      if kind == Left {
        let (dleaf, kh0) = match
          compile_join_pipeline(
            left, preserve_order, leaves, steps, catalog, stats,
          ) {
          Some(x) => x
          None => return None
        }
        let (_, kd, kv, kn) = unpack_int_col_vec(
          leaves[l_key_leaf].ct.cols[l_key_base],
        )
        match right {
          HJLeaf(leaf_id=r_lid, ..) if leaf_has_pk_index(
              leaves[r_lid],
              r_key_base,
            ) => {
            let pk_leaf = leaves[r_lid]
            match pk_leaf.ct.indexes[r_key_base] {
              DenseIdentityPK(min_key~, max_key~) => {
                steps.push(
                  LProbePK(
                    is_left_join=true,
                    key_leaf=l_key_leaf,
                    key_data=kd,
                    key_valid=kv,
                    key_nulls=kn,
                    pk_leaf~,
                    min_key~,
                    max_key~,
                    is_dense_id=true,
                    row_of_key=[],
                    right_all_leaves=r_leaves,
                  ),
                )
                return Some((dleaf, kh0))
              }
              UniqueDirect(min_key~, max_key~, row_of_key~) => {
                steps.push(
                  LProbePK(
                    is_left_join=true,
                    key_leaf=l_key_leaf,
                    key_data=kd,
                    key_valid=kv,
                    key_nulls=kn,
                    pk_leaf~,
                    min_key~,
                    max_key~,
                    is_dense_id=false,
                    row_of_key~,
                    right_all_leaves=r_leaves,
                  ),
                )
                return Some((dleaf, kh0))
              }
              _ => ()
            }
          }
          HJLeaf(leaf_id=r_lid, ..) => {
            let r_leaf = leaves[r_lid]
            let r_span = (r_leaf.e0 - r_leaf.s0).to_double()
            if r_span > 0.0 && l_est <= r_span * 0.15 {
              match r_leaf.ct.ensure_fk_csr(r_key_base) {
                Some(ucsr) => {
                  steps.push(
                    LProbeUnclusteredCSR(
                      is_left_join=true,
                      key_leaf=l_key_leaf,
                      key_data=kd,
                      key_valid=kv,
                      key_nulls=kn,
                      u_leaf=r_leaf,
                      ucsr~,
                      right_all_leaves=r_leaves,
                      touched_runs=0,
                    ),
                  )
                  return Some((dleaf, kh0))
                }
                None => ()
              }
            }
          }
          _ => ()
        }
        let mut collapse_ok = r_can_filter_collapse
        if collapse_ok {
          for cc in r_count_only_cols {
            if col_vec_has_nulls(leaves[cc.0].ct.cols[cc.1]) {
              collapse_ok = false
              break
            }
          }
        }
        let eff_live : FixedArray[Int32] = if collapse_ok {
          []
        } else {
          r_live_leaves
        }
        let lookup = match
          build_lookup_from_node(
            right, r_key_leaf, r_key_base, eff_live, leaves, catalog, stats,
          ) {
          Some(lk) => lk
          None => return None
        }
        steps.push(
          LHashLookup(
            is_left_join=true,
            key_leaf=l_key_leaf,
            key_data=kd,
            key_valid=kv,
            key_nulls=kn,
            lookup~,
            right_all_leaves=r_leaves,
          ),
        )
        return Some((dleaf, kh0))
      }

      let left_order_ok = !preserve_order ||
        is_merge_join ||
        !hj_build_left ||
        csr_order_ok(l_asc_check, leaves)
      let right_order_ok = !preserve_order ||
        (!is_merge_join && hj_build_left) ||
        csr_order_ok(r_asc_check, leaves)

      // Priority 1A: Multi-row ClusteredCSR / MultiCSR on `right`
      if left_order_ok {
        match right {
          HJLeaf(leaf_id=r_lid, ..) if !leaf_has_pk_index(
              leaves[r_lid],
              r_key_base,
            ) => {
            let r_leaf = leaves[r_lid]
            let r_span = (r_leaf.e0 - r_leaf.s0).to_double()
            let r_unfilt_ok = r_leaf.preds.is_empty() &&
              r_leaf.s0 == 0 &&
              r_leaf.e0 == r_leaf.ct.nrows &&
              l_est <= r_leaf.ct.nrows.to_double() * 4.0
            let r_multi_ok = l_leaf_cnt >= 2 && l_est <= r_span * 4.0
            match leaf_get_clustered_csr(r_leaf, r_key_base) {
              Some(csr) if is_merge_join ||
                l_est <= r_span * 0.65 ||
                r_unfilt_ok ||
                r_multi_ok => {
                let (dleaf, kh0) = match
                  compile_join_pipeline(
                    left, preserve_order, leaves, steps, catalog, stats,
                  ) {
                  Some(x) => x
                  None => return None
                }
                let (_, kd, kv, kn) = unpack_int_col_vec(
                  leaves[l_key_leaf].ct.cols[l_key_base],
                )
                steps.push(
                  LProbeCSR(
                    key_leaf=l_key_leaf,
                    key_base=l_key_base,
                    key_data=kd,
                    key_valid=kv,
                    key_nulls=kn,
                    csr_leaf=r_leaf,
                    csr~,
                    touched_runs=0,
                  ),
                )
                return Some((dleaf, kh0))
              }
              _ => ()
            }
          }
          _ => ()
        }
      }

      // Priority 1B: Multi-row ClusteredCSR / MultiCSR on `left`
      if right_order_ok {
        match left {
          HJLeaf(leaf_id=l_lid, ..) if !leaf_has_pk_index(
              leaves[l_lid],
              l_key_base,
            ) => {
            let l_leaf = leaves[l_lid]
            let l_span = (l_leaf.e0 - l_leaf.s0).to_double()
            let l_unfilt_ok = l_leaf.preds.is_empty() &&
              l_leaf.s0 == 0 &&
              l_leaf.e0 == l_leaf.ct.nrows &&
              r_est <= l_leaf.ct.nrows.to_double() * 4.0
            let l_multi_ok = r_leaf_cnt >= 2 && r_est <= l_span * 4.0
            match leaf_get_clustered_csr(l_leaf, l_key_base) {
              Some(csr) if r_est <= l_span * 0.65 || l_unfilt_ok || l_multi_ok => {
                let (dleaf, kh0) = match
                  compile_join_pipeline(
                    right, preserve_order, leaves, steps, catalog, stats,
                  ) {
                  Some(x) => x
                  None => return None
                }
                let (_, kd, kv, kn) = unpack_int_col_vec(
                  leaves[r_key_leaf].ct.cols[r_key_base],
                )
                steps.push(
                  LProbeCSR(
                    key_leaf=r_key_leaf,
                    key_base=r_key_base,
                    key_data=kd,
                    key_valid=kv,
                    key_nulls=kn,
                    csr_leaf=l_leaf,
                    csr~,
                    touched_runs=0,
                  ),
                )
                return Some((dleaf, kh0))
              }
              _ => ()
            }
          }
          _ => ()
        }
      }

      // Priority 1C: Selective `left` driving lazy `UnclusteredCSR` on `right`
      if !preserve_order {
        match right {
          HJLeaf(leaf_id=r_lid, ..) => {
            let r_leaf = leaves[r_lid]
            if ucsr_beats_fact_scan(l_est, r_leaf, r_key_base, r_est) {
              match r_leaf.ct.ensure_fk_csr(r_key_base) {
                Some(ucsr) => {
                  let (dleaf, kh0) = match
                    compile_join_pipeline(
                      left, preserve_order, leaves, steps, catalog, stats,
                    ) {
                    Some(x) => x
                    None => return None
                  }
                  let (_, kd, kv, kn) = unpack_int_col_vec(
                    leaves[l_key_leaf].ct.cols[l_key_base],
                  )
                  let mut kh = kh0
                  if kh is None && l_key_leaf == dleaf.leaf_id {
                    kh = Some({
                      base_col: l_key_base,
                      min_k: ucsr.min_key,
                      max_k: ucsr.max_key,
                    })
                  }
                  steps.push(
                    LProbeUnclusteredCSR(
                      is_left_join=false,
                      key_leaf=l_key_leaf,
                      key_data=kd,
                      key_valid=kv,
                      key_nulls=kn,
                      u_leaf=r_leaf,
                      ucsr~,
                      right_all_leaves=[],
                      touched_runs=0,
                    ),
                  )
                  return Some((dleaf, kh))
                }
                None => ()
              }
            }
          }
          _ => ()
        }
      }

      // Priority 1D: Selective `right` driving lazy `UnclusteredCSR` on `left`
      if !preserve_order {
        match left {
          HJLeaf(leaf_id=l_lid, ..) => {
            let l_leaf = leaves[l_lid]
            if ucsr_beats_fact_scan(r_est, l_leaf, l_key_base, l_est) {
              match l_leaf.ct.ensure_fk_csr(l_key_base) {
                Some(ucsr) => {
                  let (dleaf, kh0) = match
                    compile_join_pipeline(
                      right, preserve_order, leaves, steps, catalog, stats,
                    ) {
                    Some(x) => x
                    None => return None
                  }
                  let (_, kd, kv, kn) = unpack_int_col_vec(
                    leaves[r_key_leaf].ct.cols[r_key_base],
                  )
                  let mut kh = kh0
                  if kh is None && r_key_leaf == dleaf.leaf_id {
                    kh = Some({
                      base_col: r_key_base,
                      min_k: ucsr.min_key,
                      max_k: ucsr.max_key,
                    })
                  }
                  steps.push(
                    LProbeUnclusteredCSR(
                      is_left_join=false,
                      key_leaf=r_key_leaf,
                      key_data=kd,
                      key_valid=kv,
                      key_nulls=kn,
                      u_leaf=l_leaf,
                      ucsr~,
                      right_all_leaves=[],
                      touched_runs=0,
                    ),
                  )
                  return Some((dleaf, kh))
                }
                None => ()
              }
            }
          }
          _ => ()
        }
      }

      // Priority 2: Zero-build `LProbePK` chain on `right` or `left`
      let can_pk_r = left_order_ok &&
        can_pk_chain(right, r_key_leaf, r_key_base, leaves)
      let can_pk_l = right_order_ok &&
        can_pk_chain(left, l_key_leaf, l_key_base, leaves)
      if can_pk_r && (!can_pk_l || l_est <= r_est) {
        let (dleaf, kh0) = match
          compile_join_pipeline(
            left, preserve_order, leaves, steps, catalog, stats,
          ) {
          Some(x) => x
          None => return None
        }
        let prev_len = steps.length()
        if emit_pk_chain(
            right, l_key_leaf, l_key_base, r_key_leaf, r_key_base, leaves, steps,
          ) {
          let mut kh = kh0
          if kh is None &&
            l_key_leaf == dleaf.leaf_id &&
            steps.length() > prev_len {
            match steps[prev_len] {
              LProbePK(pk_leaf~, min_key~, is_dense_id=true, ..) =>
                if pk_leaf.s0 < pk_leaf.e0 {
                  let eff_lo = min_key + pk_leaf.s0
                  let eff_hi = min_key + (pk_leaf.e0 - 1)
                  kh = Some({
                    base_col: l_key_base,
                    min_k: eff_lo,
                    max_k: eff_hi,
                  })
                }
              _ => ()
            }
          }
          return Some((dleaf, kh))
        }
        while steps.length() > prev_len {
          let _ = steps.pop()
        }
      }
      if can_pk_l {
        let (dleaf, kh0) = match
          compile_join_pipeline(
            right, preserve_order, leaves, steps, catalog, stats,
          ) {
          Some(x) => x
          None => return None
        }
        let prev_len = steps.length()
        if emit_pk_chain(
            left, r_key_leaf, r_key_base, l_key_leaf, l_key_base, leaves, steps,
          ) {
          let mut kh = kh0
          if kh is None &&
            r_key_leaf == dleaf.leaf_id &&
            steps.length() > prev_len {
            match steps[prev_len] {
              LProbePK(pk_leaf~, min_key~, is_dense_id=true, ..) =>
                if pk_leaf.s0 < pk_leaf.e0 {
                  let eff_lo = min_key + pk_leaf.s0
                  let eff_hi = min_key + (pk_leaf.e0 - 1)
                  kh = Some({
                    base_col: r_key_base,
                    min_k: eff_lo,
                    max_k: eff_hi,
                  })
                }
              _ => ()
            }
          }
          return Some((dleaf, kh))
        }
        while steps.length() > prev_len {
          let _ = steps.pop()
        }
      }

      // Priority 3: General ZoneMap-allocated `DirFilter` / `DirMap1` / `DirChain` hash lookup
      let build_on_left = if preserve_order {
        if is_merge_join {
          false
        } else {
          hj_build_left
        }
      } else {
        l_est <= r_est
      }
      if build_on_left {
        let lookup = match
          build_lookup_from_node(
            left, l_key_leaf, l_key_base, l_live_leaves, leaves, catalog, stats,
          ) {
          Some(lk) => lk
          None => return None
        }
        let (dleaf, kh0) = match
          compile_join_pipeline(
            right, preserve_order, leaves, steps, catalog, stats,
          ) {
          Some(x) => x
          None => return None
        }
        let mut kh = kh0
        if kh is None && r_key_leaf == dleaf.leaf_id {
          match lookup {
            DirFilter(min_k~, max_k~, ..)
            | DirMap1(min_k~, max_k~, ..)
            | DirChain(min_k~, max_k~, ..) =>
              kh = Some({ base_col: r_key_base, min_k, max_k, })
            EmptyLookup => ()
          }
        }
        let (_, kd, kv, kn) = unpack_int_col_vec(
          leaves[r_key_leaf].ct.cols[r_key_base],
        )
        steps.push(
          LHashLookup(
            is_left_join=false,
            key_leaf=r_key_leaf,
            key_data=kd,
            key_valid=kv,
            key_nulls=kn,
            lookup~,
            right_all_leaves=l_leaves,
          ),
        )
        Some((dleaf, kh))
      } else {
        let lookup = match
          build_lookup_from_node(
            right, r_key_leaf, r_key_base, r_live_leaves, leaves, catalog, stats,
          ) {
          Some(lk) => lk
          None => return None
        }
        let (dleaf, kh0) = match
          compile_join_pipeline(
            left, preserve_order, leaves, steps, catalog, stats,
          ) {
          Some(x) => x
          None => return None
        }
        let mut kh = kh0
        if kh is None && l_key_leaf == dleaf.leaf_id {
          match lookup {
            DirFilter(min_k~, max_k~, ..)
            | DirMap1(min_k~, max_k~, ..)
            | DirChain(min_k~, max_k~, ..) =>
              kh = Some({ base_col: l_key_base, min_k, max_k, })
            EmptyLookup => ()
          }
        }
        let (_, kd, kv, kn) = unpack_int_col_vec(
          leaves[l_key_leaf].ct.cols[l_key_base],
        )
        steps.push(
          LHashLookup(
            is_left_join=false,
            key_leaf=l_key_leaf,
            key_data=kd,
            key_valid=kv,
            key_nulls=kn,
            lookup~,
            right_all_leaves=r_leaves,
          ),
        )
        Some((dleaf, kh))
      }
    }
  }
}

///|
fn cmp_null_flags(na : Bool, nb : Bool, asc : Bool) -> Int32 {
  if na && nb {
    0
  } else if na {
    if asc {
      1
    } else {
      -1
    }
  } else if nb {
    if asc {
      -1
    } else {
      1
    }
  } else {
    2
  }
}

///|
fn cmp_gid_slot(
  sink : HolisticAggSink,
  g_arity : Int32,
  slot : Int32,
  asc : Bool,
  ga : Int32,
  gb : Int32,
) -> Int32 {
  if slot < g_arity {
    let raw = match sink.gmode {
      GScalar => 0
      GUniqueDirect1(g_keys~, ..) => {
        let ka = g_keys[ga]
        let kb = g_keys[gb]
        if ka < kb {
          -1
        } else if ka > kb {
          1
        } else {
          0
        }
      }
      GUniqueDirect2(g_k0~, g_k1~, ..) | GHashInt2(g_k0~, g_k1~, ..) => {
        let ka = if slot == 0 { g_k0[ga] } else { g_k1[ga] }
        let kb = if slot == 0 { g_k0[gb] } else { g_k1[gb] }
        if ka < kb {
          -1
        } else if ka > kb {
          1
        } else {
          0
        }
      }
      // Sorted `StrCol.dict_vals`: integer `dict_id` order === lexicographical string order!
      GStrDictDirect(..) => if ga < gb { -1 } else if ga > gb { 1 } else { 0 }
      GStrDict1(g_dids~, ..) => {
        let da = g_dids[ga]
        let db = g_dids[gb]
        let nc = cmp_null_flags(da < 0, db < 0, asc)
        if nc != 2 {
          return nc
        }
        if da < db {
          -1
        } else if da > db {
          1
        } else {
          0
        }
      }
      GStreamInt1(g_keys~, g_nulls~, ..) | GHashInt1(g_keys~, g_nulls~, ..) => {
        let nc = cmp_null_flags(g_nulls[ga], g_nulls[gb], asc)
        if nc != 2 {
          return nc
        }
        let ka = g_keys[ga]
        let kb = g_keys[gb]
        if ka < kb {
          -1
        } else if ka > kb {
          1
        } else {
          0
        }
      }
      GHash2(g_v0~, g_v1~, ..) =>
        return if slot == 0 {
          @types.value_order_cmp(g_v0[ga], g_v0[gb], asc)
        } else {
          @types.value_order_cmp(g_v1[ga], g_v1[gb], asc)
        }
    }
    return if asc { raw } else { -raw }
  }
  let a = slot - g_arity
  let ca = sink.cnts[a][ga]
  let cb = sink.cnts[a][gb]
  match sink.aggs[a] {
    HACountStar | HACountCol(..) => {
      let raw = if ca < cb { -1 } else if ca > cb { 1 } else { 0 }
      if asc {
        raw
      } else {
        -raw
      }
    }
    HASum(..) => {
      let nc = cmp_null_flags(ca == 0, cb == 0, asc)
      if nc != 2 {
        return nc
      }
      let va = sink.sums[a][ga]
      let vb = sink.sums[a][gb]
      let raw = if va < vb { -1 } else if va > vb { 1 } else { 0 }
      if asc {
        raw
      } else {
        -raw
      }
    }
    HAAvg(..) => {
      let nc = cmp_null_flags(ca == 0, cb == 0, asc)
      if nc != 2 {
        return nc
      }
      let va = sink.sums[a][ga] / ca.to_double()
      let vb = sink.sums[a][gb] / cb.to_double()
      let raw = if va < vb { -1 } else if va > vb { 1 } else { 0 }
      if asc {
        raw
      } else {
        -raw
      }
    }
    HAMinInt(..) | HAMaxInt(..) | HAMinStr(..) | HAMaxStr(..) => {
      let nc = cmp_null_flags(ca == 0, cb == 0, asc)
      if nc != 2 {
        return nc
      }
      let va = sink.ints[a][ga]
      let vb = sink.ints[a][gb]
      let raw = if va < vb { -1 } else if va > vb { 1 } else { 0 }
      if asc {
        raw
      } else {
        -raw
      }
    }
    HAMinFloat(..) | HAMaxFloat(..) => {
      let nc = cmp_null_flags(ca == 0, cb == 0, asc)
      if nc != 2 {
        return nc
      }
      let va = sink.sums[a][ga]
      let vb = sink.sums[a][gb]
      let raw = if va < vb { -1 } else if va > vb { 1 } else { 0 }
      if asc {
        raw
      } else {
        -raw
      }
    }
  }
}

///|
fn build_agg_val_at_slot(
  sink : HolisticAggSink,
  g : Int32,
  g_arity : Int32,
  slot : Int32,
) -> @types.Value {
  if slot < g_arity {
    return match sink.gmode {
      GScalar => Null
      GUniqueDirect1(g_keys~, ..) => Int(g_keys[g])
      GUniqueDirect2(g_k0~, g_k1~, ..) | GHashInt2(g_k0~, g_k1~, ..) =>
        if slot == 0 {
          Int(g_k0[g])
        } else {
          Int(g_k1[g])
        }
      GStrDictDirect(dict_vals~, ..) => Str(dict_vals[g])
      GStrDict1(dict_vals~, g_dids~, ..) => {
        let did = g_dids[g]
        if did >= 0 {
          Str(dict_vals[did])
        } else {
          Null
        }
      }
      GStreamInt1(g_keys~, g_nulls~, ..) | GHashInt1(g_keys~, g_nulls~, ..) =>
        if g_nulls[g] {
          Null
        } else {
          Int(g_keys[g])
        }
      GHash2(g_v0~, g_v1~, ..) => if slot == 0 { g_v0[g] } else { g_v1[g] }
    }
  }
  let a = slot - g_arity
  let c = sink.cnts[a][g]
  match sink.aggs[a] {
    HACountStar | HACountCol(..) => Int(c)
    HASum(is_int~, ..) =>
      if c == 0 {
        Null
      } else if is_int {
        Int(sink.sums[a][g].to_int())
      } else {
        Float(sink.sums[a][g])
      }
    HAAvg(..) =>
      if c == 0 {
        Null
      } else {
        Float(sink.sums[a][g] / c.to_double())
      }
    HAMinInt(..) | HAMaxInt(..) =>
      if c == 0 {
        Null
      } else {
        Int(sink.ints[a][g])
      }
    HAMinFloat(..) | HAMaxFloat(..) =>
      if c == 0 {
        Null
      } else {
        Float(sink.sums[a][g])
      }
    HAMinStr(dict_vals~, ..) | HAMaxStr(dict_vals~, ..) =>
      if c == 0 {
        Null
      } else {
        Str(dict_vals[sink.ints[a][g]])
      }
  }
}

///|
fn build_agg_row_from_sink(
  sink : HolisticAggSink,
  g : Int32,
  g_arity : Int32,
  a_arity : Int32,
  agg_arity : Int32,
) -> Array[@types.Value] {
  let row = Array::make(agg_arity, @types.Value::Null)
  for s in 0..<agg_arity {
    row[s] = build_agg_val_at_slot(sink, g, g_arity, s)
  }
  let _ = a_arity
  row
}

///|
fn can_eval_having_unboxed(expr : @plan.PExpr, agg_arity : Int32) -> Bool {
  match expr {
    PLit(Bool(_)) | PLit(Null) => true
    PUnary(op=IsNull | IsNotNull, PSlot(s)) => s >= 0 && s < agg_arity
    PBinary(op=And | Or, l, r) =>
      can_eval_having_unboxed(l, agg_arity) &&
      can_eval_having_unboxed(r, agg_arity)
    PBinary(op=Eq | Ne | Lt | Le | Gt | Ge, PSlot(s), PLit(_))
    | PBinary(op=Eq | Ne | Lt | Le | Gt | Ge, PLit(_), PSlot(s)) =>
      s >= 0 && s < agg_arity
    _ => false
  }
}

///|
fn slot_is_null_in_sink(
  sink : HolisticAggSink,
  g : Int32,
  g_arity : Int32,
  slot : Int32,
) -> Bool {
  if slot < g_arity {
    match sink.gmode {
      GScalar => true
      GStrDict1(g_dids~, ..) => g_dids[g] < 0
      GStreamInt1(g_nulls~, ..) | GHashInt1(g_nulls~, ..) => g_nulls[g]
      GHash2(g_v0~, g_v1~, ..) =>
        if slot == 0 {
          g_v0[g] is Null
        } else {
          g_v1[g] is Null
        }
      _ => false
    }
  } else {
    let a = slot - g_arity
    match sink.aggs[a] {
      HACountStar | HACountCol(..) => false
      _ => sink.cnts[a][g] == 0
    }
  }
}

///|
fn eval_slot_cmp_lit_in_sink(
  sink : HolisticAggSink,
  g : Int32,
  g_arity : Int32,
  slot : Int32,
  op : @sql.BinOp,
  lit : @types.Value,
) -> Bool {
  if lit is Null {
    return false
  }
  if slot >= g_arity {
    let a = slot - g_arity
    let c = sink.cnts[a][g]
    match (sink.aggs[a], lit) {
      (HACountStar, Int(rhs)) | (HACountCol(..), Int(rhs)) =>
        return eval_int_cmp(op, c, rhs)
      (HACountStar, Float(rhs)) | (HACountCol(..), Float(rhs)) =>
        return eval_float_cmp(op, c.to_double(), rhs)
      (HASum(..), Int(rhs)) =>
        return c > 0 && eval_float_cmp(op, sink.sums[a][g], rhs.to_double())
      (HASum(..), Float(rhs)) =>
        return c > 0 && eval_float_cmp(op, sink.sums[a][g], rhs)
      (HAAvg(..), Int(rhs)) =>
        return c > 0 &&
          eval_float_cmp(op, sink.sums[a][g] / c.to_double(), rhs.to_double())
      (HAAvg(..), Float(rhs)) =>
        return c > 0 && eval_float_cmp(op, sink.sums[a][g] / c.to_double(), rhs)
      (HAMinInt(..), Int(rhs)) | (HAMaxInt(..), Int(rhs)) =>
        return c > 0 && eval_int_cmp(op, sink.ints[a][g], rhs)
      (HAMinFloat(..), Float(rhs)) | (HAMaxFloat(..), Float(rhs)) =>
        return c > 0 && eval_float_cmp(op, sink.sums[a][g], rhs)
      _ => ()
    }
  }
  let sv = build_agg_val_at_slot(sink, g, g_arity, slot)
  match @types.sql_compare(sv, lit) {
    Some(cmp) =>
      match op {
        Eq => cmp == 0
        Ne => cmp != 0
        Lt => cmp < 0
        Le => cmp <= 0
        Gt => cmp > 0
        Ge => cmp >= 0
        _ => false
      }
    None => false
  }
}

///|
fn eval_having_unboxed(
  expr : @plan.PExpr,
  sink : HolisticAggSink,
  g : Int32,
  g_arity : Int32,
) -> Bool {
  match expr {
    PLit(Bool(b)) => b
    PLit(Null) => false
    PUnary(op=IsNull, PSlot(s)) => slot_is_null_in_sink(sink, g, g_arity, s)
    PUnary(op=IsNotNull, PSlot(s)) => !slot_is_null_in_sink(sink, g, g_arity, s)
    PBinary(op=And, l, r) =>
      eval_having_unboxed(l, sink, g, g_arity) &&
      eval_having_unboxed(r, sink, g, g_arity)
    PBinary(op=Or, l, r) =>
      eval_having_unboxed(l, sink, g, g_arity) ||
      eval_having_unboxed(r, sink, g, g_arity)
    PBinary(op=Eq | Ne | Lt | Le | Gt | Ge as op, PSlot(s), PLit(v)) =>
      eval_slot_cmp_lit_in_sink(sink, g, g_arity, s, op, v)
    PBinary(op=Eq | Ne | Lt | Le | Gt | Ge as op, PLit(v), PSlot(s)) => {
      let flipped : @sql.BinOp = match op {
        Lt => Gt
        Le => Ge
        Gt => Lt
        Ge => Le
        _ => op
      }
      eval_slot_cmp_lit_in_sink(sink, g, g_arity, s, flipped, v)
    }
    _ => false
  }
}

///|
fn is_unique_per_driving_row(
  gl : Int32,
  gb : Int32,
  gn : Bool,
  dleaf : HLeafBound,
  trailing_csr : (Int32, Int32, Int32, Int32)?,
) -> Bool {
  if gn {
    return false
  }
  if gl == dleaf.leaf_id && leaf_has_pk_index(dleaf, gb) {
    return true
  }
  match trailing_csr {
    Some((ckl, ckb, cl_id, c_col)) =>
      gl == cl_id &&
      gb == c_col &&
      ckl == dleaf.leaf_id &&
      leaf_has_pk_index(dleaf, ckb)
    None => false
  }
}

///|
fn try_exec_holistic_prog(
  prog : @plan.HolisticProgram,
  out_names : Array[String],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
  o8 : Bool,
) -> @types.QueryResult? raise @types.SqlOptError {
  let nleaves = prog.leaves.length()
  let leaves : Array[HLeafBound] = []
  for i in 0..<nleaves {
    match bind_leaf_ir(prog.leaves[i], catalog) {
      Some(lb) => leaves.push(lb)
      None => return None
    }
  }
  let (is_stream_agg, g_base0, g_base1, g_arity) : (Bool, Int32, Int32, Int32) = match
    prog.group_ir {
    HGScalarIR => (false, -1, -1, 0)
    HGOneIR(base_col~, is_stream~, ..) => (is_stream, base_col, -1, 1)
    HGTwoIR(base0~, base1~, ..) => (false, base0, base1, 2)
  }
  let haggs : Array[HAggKind] = []
  for air in prog.aggs {
    match air {
      HACountStarIR => haggs.push(HACountStar)
      HACountColIR(leaf_id~, base_col~, leaf_null~) =>
        haggs.push(
          HACountCol(
            leaf_id~,
            col_vec=leaves[leaf_id].ct.cols[base_col],
            leaf_null~,
          ),
        )
      HACountExprIR(expr~) =>
        match bind_hnum_ir(expr, leaves) {
          Some(fe) if !fe.can_be_null() => haggs.push(HACountStar)
          _ => return None
        }
      HASumIR(expr~) =>
        match bind_hnum_ir(expr, leaves) {
          Some(fe) =>
            haggs.push(
              HASum(fe~, nonnull=!fe.can_be_null(), is_int=fe.is_int_type()),
            )
          None => return None
        }
      HAAvgIR(expr~) =>
        match bind_hnum_ir(expr, leaves) {
          Some(fe) => haggs.push(HAAvg(fe~, nonnull=!fe.can_be_null()))
          None => return None
        }
      HAMinIR(leaf_id~, base_col~, leaf_null~)
      | HAMaxIR(leaf_id~, base_col~, leaf_null~) => {
        let is_min = air is HAMinIR(..)
        let cv = leaves[leaf_id].ct.cols[base_col]
        match cv {
          IntCol(data~, valid~, has_nulls~) =>
            haggs.push(
              if is_min {
                HAMinInt(leaf_id~, leaf_null~, data~, valid~, has_nulls~)
              } else {
                HAMaxInt(leaf_id~, leaf_null~, data~, valid~, has_nulls~)
              },
            )
          FloatCol(data~, valid~, has_nulls~) =>
            haggs.push(
              if is_min {
                HAMinFloat(leaf_id~, leaf_null~, data~, valid~, has_nulls~)
              } else {
                HAMaxFloat(leaf_id~, leaf_null~, data~, valid~, has_nulls~)
              },
            )
          StrCol(dict_ids~, dict_vals~, valid~, has_nulls~, ..) =>
            haggs.push(
              if is_min {
                HAMinStr(
                  leaf_id~,
                  dict_ids~,
                  dict_vals~,
                  valid~,
                  has_nulls~,
                  leaf_null~,
                )
              } else {
                HAMaxStr(
                  leaf_id~,
                  dict_ids~,
                  dict_vals~,
                  valid~,
                  has_nulls~,
                  leaf_null~,
                )
              },
            )
          _ => return None
        }
      }
    }
  }
  let steps : Array[HLinearStep] = []
  let (dleaf, kh) = match
    compile_join_pipeline(
      prog.join_root,
      is_stream_agg,
      leaves,
      steps,
      catalog,
      stats,
    ) {
    Some(x) => x
    None => return None
  }
  hoist_1to1_before_csr(steps)
  let mut o8_ok = o8
  if o8_ok {
    let (ds0, de0) = tighten_bounds_by_kr(dleaf, kh)
    if de0 - ds0 < 256 {
      o8_ok = false
    }
  }
  if o8_ok {
    for st in steps {
      match st {
        LProbePK(is_left_join=true, ..)
        | LProbeUnclusteredCSR(is_left_join=true, ..)
        | LHashLookup(is_left_join=true, ..)
        | LSemiAntiCSR(..)
        | LSemiAntiOffsets(..)
        | LSemiAntiUnclusteredCSR(..)
        | LSemiAntiBits(..) => {
          o8_ok = false
          break
        }
        _ => ()
      }
    }
  }
  let cpreds : FixedArray[FixedArray[CPred]]? = if o8_ok {
    build_cpreds(leaves)
  } else {
    None
  }
  let _ = is_stream_agg

  // Detect whether pipeline is at-most-1-group-per-driving-row eligible for `GUniqueDirect`:
  let nst = steps.length()
  let has_trail_csr = nst > 0 && steps[nst - 1] is LProbeCSR(..)
  let prefix_len = if has_trail_csr { nst - 1 } else { nst }
  let mut prefix_1to1 = true
  for si in 0..<prefix_len {
    if !steps[si].is_strict_1to1() && !(steps[si] is LProbePK(..)) {
      prefix_1to1 = false
      break
    }
  }
  let trailing_csr_info : (Int32, Int32, Int32, Int32)? = if has_trail_csr {
    match steps[nst - 1] {
      LProbeCSR(key_leaf~, key_base~, key_nulls=false, csr_leaf~, csr~, ..) =>
        Some((key_leaf, key_base, csr_leaf.leaf_id, csr.col_idx))
      _ => None
    }
  } else {
    None
  }
  let csr_leaf_id = match trailing_csr_info {
    Some((_, _, cl_id, _)) => cl_id
    None => -1
  }
  let csr_key_col = match trailing_csr_info {
    Some((_, _, _, c_col)) => c_col
    None => -1
  }

  let (gmode, init_cap) : (HGroupMode, Int32) = match prog.group_ir {
    HGScalarIR => (GScalar, 1)
    HGOneIR(leaf_id~, base_col~, leaf_null~, is_stream~, max_groups~) =>
      match leaves[leaf_id].ct.cols[base_col] {
        StrCol(dict_ids~, dict_vals~, valid~, has_nulls~, ..) if !is_stream &&
          dict_vals.length() <= 65536 => {
          let nd = dict_vals.length()
          if !leaf_null && !has_nulls && nd > 0 {
            let agg0_guarantees_cnt = haggs.length() >= 1 &&
              (
                haggs[0] is HACountStar ||
                haggs[0] is HASum(nonnull=true, ..) ||
                haggs[0] is HAAvg(nonnull=true, ..)
              )
            let needs_seen = !agg0_guarantees_cnt
            (
              GStrDictDirect(
                leaf_id~,
                dict_ids~,
                dict_vals~,
                nd~,
                needs_seen~,
                seen=if needs_seen { FixedArray::make(nd, false) } else { [] },
              ),
              nd,
            )
          } else {
            (
              GStrDict1(
                leaf_id~,
                leaf_null~,
                dict_ids~,
                dict_vals~,
                valid~,
                has_nulls~,
                did_to_gid=FixedArray::make(nd, -1),
                null_gid=-1,
                g_dids=[],
              ),
              if nd < 32 {
                nd + 2
              } else {
                32
              },
            )
          }
        }
        IntCol(data~, valid~, has_nulls~) =>
          if is_stream {
            (
              GStreamInt1(
                leaf_id~,
                leaf_null~,
                data~,
                valid~,
                has_nulls~,
                max_groups~,
                has_last=false,
                last_isnull=false,
                last_k=0,
                last_gid=-1,
                g_keys=[],
                g_nulls=[],
              ),
              if max_groups > 0 && max_groups < 64 {
                max_groups + 2
              } else {
                32
              },
            )
          } else if !has_nulls &&
            prefix_1to1 &&
            is_unique_per_driving_row(
              leaf_id, base_col, leaf_null, dleaf, trailing_csr_info,
            ) {
            (
              GUniqueDirect1(
                d_lid=dleaf.leaf_id,
                leaf_id~,
                data~,
                last_d_row=-1,
                last_gid=-1,
                g_keys=[],
              ),
              32,
            )
          } else {
            (
              GHashInt1(
                leaf_id~,
                leaf_null~,
                data~,
                valid~,
                has_nulls~,
                ht_cap=64,
                ht_keys=FixedArray::make(64, 0),
                ht_gids=FixedArray::make(64, -1),
                null_gid=-1,
                has_last=false,
                last_k=0,
                last_gid=-1,
                g_keys=[],
                g_nulls=[],
              ),
              32,
            )
          }
        _ => return None
      }
    HGTwoIR(leaf0~, base0~, lnull0~, leaf1~, base1~, lnull1~) => {
      let cv0 = leaves[leaf0].ct.cols[base0]
      let cv1 = leaves[leaf1].ct.cols[base1]
      match (cv0, cv1) {
        (
          IntCol(data=d0, has_nulls=false, ..),
          IntCol(data=d1, has_nulls=false, ..),
        ) if !lnull0 && !lnull1 => {
          let const_over_csr = !has_trail_csr ||
            (
              (leaf0 != csr_leaf_id || base0 == csr_key_col) &&
              (leaf1 != csr_leaf_id || base1 == csr_key_col)
            )
          let uniq_ok = prefix_1to1 &&
            const_over_csr &&
            (
              is_unique_per_driving_row(
                leaf0, base0, lnull0, dleaf, trailing_csr_info,
              ) ||
              is_unique_per_driving_row(
                leaf1, base1, lnull1, dleaf, trailing_csr_info,
              )
            )
          if uniq_ok {
            (
              GUniqueDirect2(
                d_lid=dleaf.leaf_id,
                leaf0~,
                d0~,
                leaf1~,
                d1~,
                last_d_row=-1,
                last_gid=-1,
                g_k0=[],
                g_k1=[],
              ),
              32,
            )
          } else {
            (
              GHashInt2(
                leaf0~,
                d0~,
                leaf1~,
                d1~,
                ht_cap=128,
                ht_keys=FixedArray::make(128, 0UL),
                ht_gids=FixedArray::make(128, -1),
                has_last=false,
                last_u=0UL,
                last_gid=-1,
                g_k0=[],
                g_k1=[],
              ),
              64,
            )
          }
        }
        _ => {
          if !(cv0 is IntCol(..) || cv0 is StrCol(..)) ||
            !(cv1 is IntCol(..) || cv1 is StrCol(..)) {
            return None
          }
          (
            GHash2(
              leaf0~,
              cv0~,
              lnull0~,
              leaf1~,
              cv1~,
              lnull1~,
              ht_cap=64,
              ht_keys=FixedArray::make(64, 0UL),
              ht_gids=FixedArray::make(64, -1),
              g_v0=[],
              g_v1=[],
            ),
            32,
          )
        }
      }
    }
  }

  let sink = HolisticAggSink::new(gmode, haggs, init_cap)
  exec_root_linear_into_sink(
    dleaf,
    kh,
    steps,
    prog.agg_live_mask,
    g_base0,
    g_base1,
    nleaves,
    sink,
    catalog,
    stats,
    cpreds,
  )

  match sink.gmode {
    GHashInt1(..)
    | GHashInt2(..)
    | GHash2(..)
    | GStrDict1(..)
    | GStrDictDirect(..) => {
      let mut pushed = sink.rows_pushed
      if pushed == 0 {
        match sink.gmode {
          GStrDictDirect(nd~, ..) =>
            for d in 0..<nd {
              if d < sink.cnt0.length() {
                pushed += sink.cnt0[d]
              }
            }
          _ => ()
        }
      }
      if pushed > 0 {
        stats.hash_probes += @types.valid_word_count(pushed)
        stats.logical_hash_probes += pushed
      }
      if sink.num_g > 0 && !(sink.gmode is GStrDictDirect(..)) {
        stats.logical_hash_builds += sink.num_g
      }
    }
    _ => ()
  }
  let mut active_gids : Array[Int32] = match sink.gmode {
    GStrDictDirect(nd~, needs_seen~, seen~, ..) => {
      let ag : Array[Int32] = []
      for d in 0..<nd {
        if (if needs_seen { seen[d] } else { sink.cnt0[d] > 0 }) {
          ag.push(d)
        }
      }
      ag
    }
    _ => {
      let n = sink.num_g
      if n == 0 {
        []
      } else {
        let ag = Array::make(n, 0)
        for g in 0..<n {
          ag[g] = g
        }
        ag
      }
    }
  }

  let ng0 = active_gids.length()
  if ng0 == 0 {
    stats.output_rows = 0
    return Some({ columns: out_names, rows: [], stats, })
  }
  stats.tuples_evaluated += @types.valid_word_count(ng0)

  let a_arity = haggs.length()
  let agg_arity = g_arity + a_arity

  // Fast Unboxed Path: no HAVING or unboxable HAVING, slot-based/empty sort, slot-based/identity projection!
  let sort_fast = !(prog.sort_ir is HSGeneral(..))
  let proj_fast = !(prog.proj_ir is HPGeneral(..))
  let having_unboxed = match prog.having {
    None => true
    Some(hp) => sort_fast && proj_fast && can_eval_having_unboxed(hp, agg_arity)
  }
  if having_unboxed && sort_fast && proj_fast {
    let dict_sorted_asc = sink.gmode is GStrDictDirect(..)
    match prog.having {
      None => ()
      Some(hp) => {
        stats.predicate_evals += @types.valid_word_count(ng0)
        let kept : Array[Int32] = []
        for g in active_gids {
          if eval_having_unboxed(hp, sink, g, g_arity) {
            kept.push(g)
          }
        }
        active_gids = kept
      }
    }
    let ng = active_gids.length()
    if ng == 0 {
      stats.output_rows = 0
      return Some({ columns: out_names, rows: [], stats, })
    }
    let s_lo = if prog.offset < 0 {
      0
    } else if prog.offset > ng {
      ng
    } else {
      prog.offset
    }
    let out_len = match prog.limit {
      Some(lim) => @verified.topk_slice_bounds_safe(ng, prog.offset, lim)
      None => ng - s_lo
    }
    let s_hi = s_lo + out_len
    if out_len <= 0 {
      stats.output_rows = 0
      return Some({ columns: out_names, rows: [], stats, })
    }
    if ng > 1 {
      let already_ordered = match prog.sort_ir {
        HSNone => true
        HSSingleSlot(slot=0, asc=true) if dict_sorted_asc && g_arity == 1 =>
          true
        _ => false
      }
      if !already_ordered {
        match prog.sort_ir {
          HSNone => ()
          HSSingleSlot(slot=0, asc=false) if dict_sorted_asc && g_arity == 1 => {
            stats.sort_comparisons += @types.valid_word_count(ng)
            stats.logical_sort_cmps += ng
            let mut l = 0
            let mut r = ng - 1
            while l < r {
              let tmp = active_gids[l]
              active_gids[l] = active_gids[r]
              active_gids[r] = tmp
              l += 1
              r -= 1
            }
          }
          HSSingleSlot(slot~, asc~) => {
            stats.sort_comparisons += @types.valid_word_count(ng)
            stats.logical_sort_cmps += ng
            if prog.limit is Some(_) && s_hi <= 64 && ng > s_hi {
              for i in 1..<s_hi {
                let cg = active_gids[i]
                let mut j = i - 1
                while j >= 0 &&
                      cmp_gid_slot(sink, g_arity, slot, asc, active_gids[j], cg) >
                      0 {
                  active_gids[j + 1] = active_gids[j]
                  j -= 1
                }
                active_gids[j + 1] = cg
              }
              for i in s_hi..<ng {
                let cg = active_gids[i]
                if @verified.topk_heap_accept(
                    s_hi,
                    s_hi,
                    cmp_gid_slot(
                      sink,
                      g_arity,
                      slot,
                      asc,
                      active_gids[s_hi - 1],
                      cg,
                    ) >
                    0,
                  ) {
                  let mut j = s_hi - 2
                  while j >= 0 &&
                        cmp_gid_slot(
                          sink,
                          g_arity,
                          slot,
                          asc,
                          active_gids[j],
                          cg,
                        ) >
                        0 {
                    active_gids[j + 1] = active_gids[j]
                    j -= 1
                  }
                  active_gids[j + 1] = cg
                }
              }
            } else if ng <= 64 {
              for i in 1..<ng {
                let cg = active_gids[i]
                let mut j = i - 1
                while j >= 0 &&
                      cmp_gid_slot(sink, g_arity, slot, asc, active_gids[j], cg) >
                      0 {
                  active_gids[j + 1] = active_gids[j]
                  j -= 1
                }
                active_gids[j + 1] = cg
              }
            } else {
              active_gids.sort_by((a, b) => {
                cmp_gid_slot(sink, g_arity, slot, asc, a, b)
              })
            }
          }
          HSTwoSlots(s0~, asc0~, s1~, asc1~) => {
            stats.sort_comparisons += @types.valid_word_count(ng)
            stats.logical_sort_cmps += ng
            if prog.limit is Some(_) && s_hi <= 64 && ng > s_hi {
              for i in 1..<s_hi {
                let cg = active_gids[i]
                let mut j = i - 1
                while j >= 0 &&
                      ({
                        let c0 = cmp_gid_slot(
                          sink,
                          g_arity,
                          s0,
                          asc0,
                          active_gids[j],
                          cg,
                        )
                        (if c0 != 0 {
                          c0
                        } else {
                          cmp_gid_slot(
                            sink,
                            g_arity,
                            s1,
                            asc1,
                            active_gids[j],
                            cg,
                          )
                        }) >
                        0
                      }) {
                  active_gids[j + 1] = active_gids[j]
                  j -= 1
                }
                active_gids[j + 1] = cg
              }
              for i in s_hi..<ng {
                let cg = active_gids[i]
                let c_tail = {
                  let c0 = cmp_gid_slot(
                    sink,
                    g_arity,
                    s0,
                    asc0,
                    active_gids[s_hi - 1],
                    cg,
                  )
                  if c0 != 0 {
                    c0
                  } else {
                    cmp_gid_slot(
                      sink,
                      g_arity,
                      s1,
                      asc1,
                      active_gids[s_hi - 1],
                      cg,
                    )
                  }
                }
                if @verified.topk_heap_accept(s_hi, s_hi, c_tail > 0) {
                  let mut j = s_hi - 2
                  while j >= 0 &&
                        ({
                          let c0 = cmp_gid_slot(
                            sink,
                            g_arity,
                            s0,
                            asc0,
                            active_gids[j],
                            cg,
                          )
                          (if c0 != 0 {
                            c0
                          } else {
                            cmp_gid_slot(
                              sink,
                              g_arity,
                              s1,
                              asc1,
                              active_gids[j],
                              cg,
                            )
                          }) >
                          0
                        }) {
                    active_gids[j + 1] = active_gids[j]
                    j -= 1
                  }
                  active_gids[j + 1] = cg
                }
              }
            } else if ng <= 64 {
              for i in 1..<ng {
                let cg = active_gids[i]
                let mut j = i - 1
                while j >= 0 &&
                      ({
                        let c0 = cmp_gid_slot(
                          sink,
                          g_arity,
                          s0,
                          asc0,
                          active_gids[j],
                          cg,
                        )
                        (if c0 != 0 {
                          c0
                        } else {
                          cmp_gid_slot(
                            sink,
                            g_arity,
                            s1,
                            asc1,
                            active_gids[j],
                            cg,
                          )
                        }) >
                        0
                      }) {
                  active_gids[j + 1] = active_gids[j]
                  j -= 1
                }
                active_gids[j + 1] = cg
              }
            } else {
              active_gids.sort_by((a, b) => {
                let c0 = cmp_gid_slot(sink, g_arity, s0, asc0, a, b)
                if c0 != 0 {
                  c0
                } else {
                  cmp_gid_slot(sink, g_arity, s1, asc1, a, b)
                }
              })
            }
          }
          HSGeneral(..) => ()
        }
      }
    }
    let final_rows : Array[Array[@types.Value]] = Array::make(out_len, [])
    match prog.proj_ir {
      HPIdentity =>
        match sink.gmode {
          GStrDictDirect(dict_vals~, ..) if g_arity == 1 && a_arity <= 2 => {
            let a0 : HAggKind? = if a_arity >= 1 {
              Some(sink.aggs[0])
            } else {
              None
            }
            let a1 : HAggKind? = if a_arity >= 2 {
              Some(sink.aggs[1])
            } else {
              None
            }
            for i in 0..<out_len {
              let g = active_gids[s_lo + i]
              let row = Array::make(agg_arity, @types.Value::Null)
              row[0] = Str(dict_vals[g])
              match a0 {
                Some(ak0) => {
                  let c = sink.cnt0[g]
                  row[1] = match ak0 {
                    HACountStar | HACountCol(..) => Int(c)
                    HASum(is_int~, ..) =>
                      if c == 0 {
                        Null
                      } else if is_int {
                        Int(sink.sum0[g].to_int())
                      } else {
                        Float(sink.sum0[g])
                      }
                    HAAvg(..) =>
                      if c == 0 {
                        Null
                      } else {
                        Float(sink.sum0[g] / c.to_double())
                      }
                    HAMinInt(..) | HAMaxInt(..) =>
                      if c == 0 {
                        Null
                      } else {
                        Int(sink.ints[0][g])
                      }
                    HAMinFloat(..) | HAMaxFloat(..) =>
                      if c == 0 {
                        Null
                      } else {
                        Float(sink.sum0[g])
                      }
                    HAMinStr(..) | HAMaxStr(..) =>
                      if c == 0 {
                        Null
                      } else {
                        Str(dict_vals[sink.ints[0][g]])
                      }
                  }
                }
                None => ()
              }
              match a1 {
                Some(ak1) => {
                  let c = sink.cnt1[g]
                  row[2] = match ak1 {
                    HACountStar | HACountCol(..) => Int(c)
                    HASum(is_int~, ..) =>
                      if c == 0 {
                        Null
                      } else if is_int {
                        Int(sink.sum1[g].to_int())
                      } else {
                        Float(sink.sum1[g])
                      }
                    HAAvg(..) =>
                      if c == 0 {
                        Null
                      } else {
                        Float(sink.sum1[g] / c.to_double())
                      }
                    HAMinInt(..) | HAMaxInt(..) =>
                      if c == 0 {
                        Null
                      } else {
                        Int(sink.ints[1][g])
                      }
                    HAMinFloat(..) | HAMaxFloat(..) =>
                      if c == 0 {
                        Null
                      } else {
                        Float(sink.sum1[g])
                      }
                    HAMinStr(..) | HAMaxStr(..) =>
                      if c == 0 {
                        Null
                      } else {
                        Str(dict_vals[sink.ints[1][g]])
                      }
                  }
                }
                None => ()
              }
              final_rows[i] = row
            }
          }
          _ =>
            for i in 0..<out_len {
              final_rows[i] = build_agg_row_from_sink(
                sink,
                active_gids[s_lo + i],
                g_arity,
                a_arity,
                agg_arity,
              )
            }
        }
      HPSlots(slots~) => {
        let pm = slots.length()
        for i in 0..<out_len {
          let g = active_gids[s_lo + i]
          let dst = Array::make(pm, @types.Value::Null)
          for j in 0..<pm {
            dst[j] = build_agg_val_at_slot(sink, g, g_arity, slots[j])
          }
          final_rows[i] = dst
        }
      }
      HPGeneral(..) => ()
    }
    stats.output_rows = out_len
    return Some({ columns: out_names, rows: final_rows, stats, })
  }

  let ng = ng0
  // General Materialized Path (complex HAVING or expression ORDER BY / Project):
  let mut empty_env_opt : Map[@plan.ColId, @types.Value]? = None
  let mut agg_rows : Array[Array[@types.Value]] = []
  match prog.having {
    None => {
      agg_rows = Array::make(ng, [])
      for i in 0..<ng {
        agg_rows[i] = build_agg_row_from_sink(
          sink,
          active_gids[i],
          g_arity,
          a_arity,
          agg_arity,
        )
      }
    }
    Some(hp) => {
      let env : Map[@plan.ColId, @types.Value] = Map([])
      empty_env_opt = Some(env)
      let saved_pe = stats.predicate_evals
      for g in active_gids {
        let r = build_agg_row_from_sink(sink, g, g_arity, a_arity, agg_arity)
        if eval_predicate(hp, r, env, catalog, stats) {
          agg_rows.push(r)
        }
      }
      stats.predicate_evals = saved_pe + @types.valid_word_count(ng)
    }
  }
  if agg_rows.is_empty() {
    stats.output_rows = 0
    return Some({ columns: out_names, rows: [], stats, })
  }
  let nr = agg_rows.length()
  if nr > 1 {
    if !(prog.sort_ir is HSNone) {
      stats.sort_comparisons += @types.valid_word_count(nr)
      stats.logical_sort_cmps += nr
    }
    match prog.sort_ir {
      HSNone => ()
      HSSingleSlot(slot~, asc~) =>
        if nr <= 64 {
          for i in 1..<nr {
            let cr = agg_rows[i]
            let cv = cr[slot]
            let mut j = i - 1
            while j >= 0 &&
                  @types.value_order_cmp(agg_rows[j][slot], cv, asc) > 0 {
              agg_rows[j + 1] = agg_rows[j]
              j -= 1
            }
            agg_rows[j + 1] = cr
          }
        } else {
          agg_rows.sort_by((a, b) => {
            @types.value_order_cmp(a[slot], b[slot], asc)
          })
        }
      HSTwoSlots(s0~, asc0~, s1~, asc1~) =>
        agg_rows.sort_by((a, b) => {
          let c0 = @types.value_order_cmp(a[s0], b[s0], asc0)
          if c0 != 0 {
            c0
          } else {
            @types.value_order_cmp(a[s1], b[s1], asc1)
          }
        })
      HSGeneral(items~) => {
        let env = match empty_env_opt {
          Some(m) => m
          None => {
            let m : Map[@plan.ColId, @types.Value] = Map([])
            empty_env_opt = Some(m)
            m
          }
        }
        let nitems = items.length()
        let key_mat : Array[Array[@types.Value]] = Array::make(nr, [])
        let ord_idx : Array[Int32] = Array::make(nr, 0)
        for ri in 0..<nr {
          let row = agg_rows[ri]
          let keys = Array::make(nitems, @types.Value::Null)
          for ki in 0..<nitems {
            keys[ki] = match items[ki].expr {
              PSlot(s) => row[s]
              _ => eval_pexpr(items[ki].expr, row, env, catalog, stats)
            }
          }
          key_mat[ri] = keys
          ord_idx[ri] = ri
        }
        ord_idx.sort_by((ia, ib) => {
          let ka = key_mat[ia]
          let kb = key_mat[ib]
          for ki in 0..<nitems {
            let c = @types.value_order_cmp(ka[ki], kb[ki], items[ki].asc)
            if c != 0 {
              return c
            }
          }
          0
        })
        let sorted : Array[Array[@types.Value]] = Array::make(nr, [])
        for ri in 0..<nr {
          sorted[ri] = agg_rows[ord_idx[ri]]
        }
        agg_rows = sorted
      }
    }
  }

  let s_lo = if prog.offset < 0 {
    0
  } else if prog.offset > nr {
    nr
  } else {
    prog.offset
  }
  let out_len = match prog.limit {
    Some(lim) => @verified.topk_slice_bounds_safe(nr, prog.offset, lim)
    None => nr - s_lo
  }
  let s_hi = s_lo + out_len
  if out_len <= 0 {
    stats.output_rows = 0
    return Some({ columns: out_names, rows: [], stats, })
  }
  let final_rows : Array[Array[@types.Value]] = match prog.proj_ir {
    HPIdentity =>
      if s_lo == 0 && s_hi == nr {
        agg_rows
      } else {
        let sub = Array::make(out_len, ([] : Array[@types.Value]))
        for i in 0..<out_len {
          sub[i] = agg_rows[s_lo + i]
        }
        sub
      }
    HPSlots(slots~) => {
      let pm = slots.length()
      let prows = Array::make(out_len, ([] : Array[@types.Value]))
      for i in 0..<out_len {
        let src = agg_rows[s_lo + i]
        let dst = Array::make(pm, @types.Value::Null)
        for j in 0..<pm {
          dst[j] = src[slots[j]]
        }
        prows[i] = dst
      }
      prows
    }
    HPGeneral(exprs~) => {
      let env = match empty_env_opt {
        Some(m) => m
        None => Map([])
      }
      let pm = exprs.length()
      let prows = Array::make(out_len, ([] : Array[@types.Value]))
      for i in 0..<out_len {
        let src = agg_rows[s_lo + i]
        let dst = Array::make(pm, @types.Value::Null)
        for j in 0..<pm {
          dst[j] = eval_pexpr(exprs[j], src, env, catalog, stats)
        }
        prows[i] = dst
      }
      prows
    }
  }
  stats.output_rows = out_len
  Some({ columns: out_names, rows: final_rows, stats, })
}

///|
pub fn execute_holistic_physical(
  plan : @plan.PhysicalPlan,
  prog_opt : @plan.HolisticProgram?,
  out_names : Array[String],
  catalog : @types.Catalog,
) -> @types.QueryResult raise @types.SqlOptError {
  match prog_opt {
    Some(prog) => {
      let stats = @types.ExecStats::new()
      match try_exec_holistic_prog(prog, out_names, catalog, stats, false) {
        Some(res) => res
        None => execute_latemat_physical(plan, out_names, catalog)
      }
    }
    None => execute_latemat_physical(plan, out_names, catalog)
  }
}

///|
pub fn execute_holistic_physical_o8(
  plan : @plan.PhysicalPlan,
  prog_opt : @plan.HolisticProgram?,
  out_names : Array[String],
  catalog : @types.Catalog,
) -> @types.QueryResult raise @types.SqlOptError {
  match prog_opt {
    Some(prog) => {
      let stats = @types.ExecStats::new()
      match try_exec_holistic_prog(prog, out_names, catalog, stats, true) {
        Some(res) => res
        None => execute_latemat_physical(plan, out_names, catalog)
      }
    }
    None => execute_latemat_physical(plan, out_names, catalog)
  }
}
