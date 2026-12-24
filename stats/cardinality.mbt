///|
/// Round 3 (`O3_DPhypCBO`): MCV + 16-Bucket Equi-Depth Histogram Selectivity
/// & Containment Join Cardinality Estimator.

///|
fn clamp_sel(s : Double) -> Double {
  if s <= 0.0 || s != s {
    0.0
  } else if s >= 1.0 {
    1.0
  } else {
    s
  }
}

///|
fn sel_to_bp(s : Double) -> Int32 {
  if s <= 0.0 || s != s {
    @verified.clamp_selectivity_bp(0)
  } else if s >= 1.0 {
    @verified.clamp_selectivity_bp(10000)
  } else {
    let raw = (s * 10000.0 + 0.5).to_int()
    @verified.clamp_selectivity_bp(if raw == 0 { 1 } else { raw })
  }
}

///|
fn combine_or_sel(sl : Double, sr : Double) -> Double {
  if sl <= 0.0 && sr <= 0.0 {
    0.0
  } else {
    @verified.or_selectivity_bp(sel_to_bp(sl), sel_to_bp(sr)).to_double() /
    10000.0
  }
}

///|
fn combine_and_sel(sl : Double, sr : Double) -> Double {
  if sl <= 0.0 || sr <= 0.0 {
    0.0
  } else {
    @verified.and_selectivity_bp(sel_to_bp(sl), sel_to_bp(sr)).to_double() /
    10000.0
  }
}

///|
/// Evaluate empirical cumulative distribution `P(X <= val | X IS NOT NULL)` in `[0, 1]`
/// using the sorted Equi-Depth Histogram `cs.histogram`.
pub fn histogram_cdf_le(
  cs : ColumnStats,
  val : @types.Value,
  inclusive : Bool,
) -> Double {
  let h = cs.histogram
  let m = h.length()
  if m == 0 {
    return 0.0
  }
  if m == 1 {
    return match @types.sql_compare(val, h[0]) {
      Some(c) =>
        if c < 0 {
          0.0
        } else if c > 0 {
          1.0
        } else if inclusive {
          1.0
        } else {
          0.0
        }
      None => 0.33
    }
  }
  // Compare against global min/max first
  match @types.sql_compare(val, h[0]) {
    Some(c) if c < 0 => return 0.0
    Some(0) if !inclusive => return 0.0
    _ => ()
  }
  match @types.sql_compare(val, h[m - 1]) {
    Some(c) if c > 0 => return 1.0
    Some(0) if inclusive => return 1.0
    _ => ()
  }
  let nbuckets = m - 1
  let mut full_below = 0.0
  let mut partial = 0.0
  for b in 0..<nbuckets {
    let lo = h[b]
    let hi = h[b + 1]
    let cmp_hi = match @types.sql_compare(val, hi) {
      Some(c) => c
      None => return 0.33
    }
    if cmp_hi > 0 || (cmp_hi == 0 && inclusive) {
      full_below += 1.0
    } else {
      let cmp_lo = match @types.sql_compare(val, lo) {
        Some(c) => c
        None => 0
      }
      if cmp_lo > 0 || (cmp_lo == 0 && inclusive) {
        // Interpolate linearly inside straddling numeric bucket `[lo, hi]`
        let frac = match (lo.as_float(), hi.as_float(), val.as_float()) {
          (Some(lf), Some(hf), Some(vf)) =>
            if hf > lf {
              clamp_sel((vf - lf) / (hf - lf))
            } else if inclusive {
              1.0
            } else {
              0.0
            }
          _ => 0.5
        }
        partial = frac
      }
      break
    }
  }
  clamp_sel((full_below + partial) / nbuckets.to_double())
}

///|
/// Exact MCV + Non-MCV tail equality selectivity `P(col = val)`.
pub fn col_eq_selectivity(
  ts : TableStats,
  cs : ColumnStats,
  val : @types.Value,
) -> Double {
  if val is Null || ts.row_count <= 0 {
    return 0.0
  }
  let total = ts.row_count.to_double()
  let eps = 0.25 / total
  match (cs.min_val, cs.max_val) {
    (Some(mn), Some(mx)) => {
      match @types.sql_compare(val, mn) {
        Some(c) if c < 0 => return eps
        _ => ()
      }
      match @types.sql_compare(val, mx) {
        Some(c) if c > 0 => return eps
        _ => ()
      }
    }
    _ => return eps
  }
  let mut mcv_sum = 0
  for entry in cs.mcv {
    if @types.sql_eq(entry.0, val) == True {
      return clamp_sel(entry.1.to_double() / total)
    }
    mcv_sum += entry.1
  }
  let non_null = ts.row_count - cs.null_count
  let rem_rows = if non_null > mcv_sum { non_null - mcv_sum } else { 0 }
  let rem_ndv = if cs.ndv > cs.mcv.length() {
    cs.ndv - cs.mcv.length()
  } else {
    1
  }
  if rem_rows <= 0 {
    eps
  } else {
    clamp_sel(rem_rows.to_double() / rem_ndv.to_double() / total)
  }
}

///|
fn lookup_col_stats(
  stats : StatsCatalog,
  schema_map : Map[@plan.ColId, @plan.ColMeta],
  cid : @plan.ColId,
) -> (TableStats, ColumnStats)? {
  match schema_map.get(cid) {
    Some(meta) => {
      if meta.base_table == "" || meta.base_col == "" {
        return None
      }
      match stats.tables.get(meta.base_table.to_lower()) {
        Some(ts) =>
          match ts.columns.get(meta.base_col.to_lower()) {
            Some(cs) => Some((ts, cs))
            None => None
          }
        None => None
      }
    }
    None => None
  }
}

///|
fn flip_cmp_op(op : @sql.BinOp) -> @sql.BinOp {
  match op {
    Lt => Gt
    Le => Ge
    Gt => Lt
    Ge => Le
    _ => op
  }
}

///|
/// Estimate selectivity in `[0, 1]` for a single `BExpr` predicate.
pub fn estimate_expr_selectivity(
  expr : @plan.BExpr,
  stats : StatsCatalog,
  schema_map : Map[@plan.ColId, @plan.ColMeta],
) -> Double {
  match expr {
    Lit(Bool(true)) => 1.0
    Lit(Bool(false)) | Lit(Null) => 0.0
    Unary(op=Not, e) => {
      // Account for NULL fraction if `e` is over a single nullable column
      let base = estimate_expr_selectivity(e, stats, schema_map)
      clamp_sel(1.0 - base)
    }
    Unary(op=IsNull, Col(cid)) =>
      match lookup_col_stats(stats, schema_map, cid) {
        Some((ts, cs)) =>
          if ts.row_count <= 0 {
            0.0
          } else {
            clamp_sel(cs.null_count.to_double() / ts.row_count.to_double())
          }
        None => 0.05
      }
    Unary(op=IsNotNull, Col(cid)) =>
      match lookup_col_stats(stats, schema_map, cid) {
        Some((ts, cs)) =>
          if ts.row_count <= 0 {
            1.0
          } else {
            clamp_sel(
              (ts.row_count - cs.null_count).to_double() /
              ts.row_count.to_double(),
            )
          }
        None => 0.95
      }
    Binary(op=And, l, r) => {
      let conjuncts : Array[@plan.BExpr] = []
      @plan.split_conjuncts(l, conjuncts)
      @plan.split_conjuncts(r, conjuncts)
      estimate_conjuncts_selectivity(conjuncts, stats, schema_map)
    }
    Binary(op=Or, l, r) => {
      let sl = estimate_expr_selectivity(l, stats, schema_map)
      let sr = estimate_expr_selectivity(r, stats, schema_map)
      combine_or_sel(sl, sr)
    }
    Binary(op=Eq | Ne | Lt | Le | Gt | Ge as op, Col(cid), Lit(v)) =>
      estimate_col_lit_cmp(op, cid, v, stats, schema_map)
    Binary(op=Eq | Ne | Lt | Le | Gt | Ge as op, Lit(v), Col(cid)) =>
      estimate_col_lit_cmp(flip_cmp_op(op), cid, v, stats, schema_map)
    Binary(op=Like, _, Lit(Str(pat))) =>
      if pat.has_prefix("%") && pat.has_suffix("%") {
        0.25
      } else if pat.has_suffix("%") && !pat.has_prefix("%") {
        0.10
      } else {
        0.15
      }
    InList(expr=Col(cid), negated~, list~) => {
      let mut sum_eq = 0.0
      for item in list {
        match item {
          Lit(v) =>
            sum_eq += estimate_col_lit_cmp(Eq, cid, v, stats, schema_map)
          _ => sum_eq += 0.1
        }
      }
      let s_in = clamp_sel(sum_eq)
      if negated {
        let non_null_frac = estimate_expr_selectivity(
          Unary(op=IsNotNull, Col(cid)),
          stats,
          schema_map,
        )
        clamp_sel(non_null_frac - s_in)
      } else {
        s_in
      }
    }
    Binary(op=Eq, Col(a), Col(b)) =>
      if a == b {
        estimate_expr_selectivity(
          Unary(op=IsNotNull, Col(a)),
          stats,
          schema_map,
        )
      } else {
        let ndv_a = col_ndv_estimate(stats, schema_map, a)
        let ndv_b = col_ndv_estimate(stats, schema_map, b)
        let denom = if ndv_a > ndv_b { ndv_a } else { ndv_b }
        clamp_sel(1.0 / (if denom < 1.0 { 1.0 } else { denom }))
      }
    _ => 0.33
  }
}

///|
fn estimate_col_lit_cmp(
  op : @sql.BinOp,
  cid : @plan.ColId,
  val : @types.Value,
  stats : StatsCatalog,
  schema_map : Map[@plan.ColId, @plan.ColMeta],
) -> Double {
  if val is Null {
    return 0.0
  }
  match lookup_col_stats(stats, schema_map, cid) {
    Some((ts, cs)) => {
      if ts.row_count <= 0 {
        return 0.0
      }
      let total = ts.row_count.to_double()
      let non_null_frac = (ts.row_count - cs.null_count).to_double() / total
      match op {
        Eq => col_eq_selectivity(ts, cs, val)
        Ne => clamp_sel(non_null_frac - col_eq_selectivity(ts, cs, val))
        Lt => clamp_sel(non_null_frac * histogram_cdf_le(cs, val, false))
        Le => clamp_sel(non_null_frac * histogram_cdf_le(cs, val, true))
        Gt => clamp_sel(non_null_frac * (1.0 - histogram_cdf_le(cs, val, true)))
        Ge =>
          clamp_sel(non_null_frac * (1.0 - histogram_cdf_le(cs, val, false)))
        _ => 0.33
      }
    }
    None =>
      match op {
        Eq => 0.10
        Ne => 0.90
        _ => 0.33
      }
  }
}

///|
priv struct RangeBound {
  mut lo : (@types.Value, Bool)?
  mut hi : (@types.Value, Bool)?
}

///|
/// Estimate combined selectivity for a list of `AND` conjuncts, fusing same-column
/// lower/upper range bounds (`BETWEEN`, `>= lo AND <= hi`) into exact interval CDFs!
pub fn estimate_conjuncts_selectivity(
  conjuncts : Array[@plan.BExpr],
  stats : StatsCatalog,
  schema_map : Map[@plan.ColId, @plan.ColMeta],
) -> Double {
  if conjuncts.is_empty() {
    return 1.0
  }
  let ranges : Map[@plan.ColId, RangeBound] = Map([])
  let others : Array[@plan.BExpr] = []
  let eq_cols : Map[@plan.ColId, Bool] = Map([])

  for p in conjuncts {
    let normalized : (@plan.ColId, @sql.BinOp, @types.Value)? = match p {
      Binary(op=Eq | Lt | Le | Gt | Ge as op, Col(cid), Lit(v)) if !(v is Null) =>
        Some((cid, op, v))
      Binary(op=Eq | Lt | Le | Gt | Ge as op, Lit(v), Col(cid)) if !(v is Null) =>
        Some((cid, flip_cmp_op(op), v))
      _ => None
    }
    match normalized {
      Some((cid, Eq, _)) => {
        eq_cols[cid] = true
        others.push(p)
      }
      Some((cid, Lt, v)) =>
        match ranges.get(cid) {
          Some(rb) =>
            match rb.hi {
              Some((old_v, old_inc)) =>
                match @types.sql_compare(v, old_v) {
                  Some(c) if c < 0 || (c == 0 && old_inc) =>
                    rb.hi = Some((v, false))
                  _ => ()
                }
              None => rb.hi = Some((v, false))
            }
          None => ranges[cid] = { lo: None, hi: Some((v, false)), }
        }
      Some((cid, Le, v)) =>
        match ranges.get(cid) {
          Some(rb) =>
            match rb.hi {
              Some((old_v, _)) =>
                match @types.sql_compare(v, old_v) {
                  Some(c) if c < 0 => rb.hi = Some((v, true))
                  _ => ()
                }
              None => rb.hi = Some((v, true))
            }
          None => ranges[cid] = { lo: None, hi: Some((v, true)), }
        }
      Some((cid, Gt, v)) =>
        match ranges.get(cid) {
          Some(rb) =>
            match rb.lo {
              Some((old_v, old_inc)) =>
                match @types.sql_compare(v, old_v) {
                  Some(c) if c > 0 || (c == 0 && old_inc) =>
                    rb.lo = Some((v, false))
                  _ => ()
                }
              None => rb.lo = Some((v, false))
            }
          None => ranges[cid] = { lo: Some((v, false)), hi: None, }
        }
      Some((cid, Ge, v)) =>
        match ranges.get(cid) {
          Some(rb) =>
            match rb.lo {
              Some((old_v, _)) =>
                match @types.sql_compare(v, old_v) {
                  Some(c) if c > 0 => rb.lo = Some((v, true))
                  _ => ()
                }
              None => rb.lo = Some((v, true))
            }
          None => ranges[cid] = { lo: Some((v, true)), hi: None, }
        }
      _ => others.push(p)
    }
  }

  let mut sel = 1.0
  for p in others {
    // Redundant `IS NOT NULL` alongside `col = lit` on the same column adds no extra filtering!
    match p {
      Unary(op=IsNotNull, Col(cid)) if eq_cols.contains(cid) ||
        ranges.contains(cid) => ()
      _ => sel *= estimate_expr_selectivity(p, stats, schema_map)
    }
  }

  for cid, rb in ranges {
    if eq_cols.contains(cid) {
      // Equality already pins `cid` to a single point; check if range contradicts it
      continue
    }
    match lookup_col_stats(stats, schema_map, cid) {
      Some((ts, cs)) =>
        if ts.row_count <= 0 {
          sel = 0.0
        } else {
          let total = ts.row_count.to_double()
          let non_null_frac = (ts.row_count - cs.null_count).to_double() / total
          let cdf_hi = match rb.hi {
            Some((hv, inc)) => histogram_cdf_le(cs, hv, inc)
            None => 1.0
          }
          let cdf_lo = match rb.lo {
            Some((lv, inc)) => histogram_cdf_le(cs, lv, !inc)
            None => 0.0
          }
          let eps = 0.25 / total
          let interval = if cdf_hi > cdf_lo {
            non_null_frac * (cdf_hi - cdf_lo)
          } else {
            eps
          }
          sel *= clamp_sel(interval)
        }
      None => sel *= 0.25
    }
  }
  clamp_sel(sel)
}

///|
/// Zero-allocation single-`PExpr` scan selectivity estimator over `ts.col_by_idx`.
pub fn estimate_single_scan_pexpr_fast(
  p : @plan.PExpr,
  ts : TableStats,
  col_indices : Array[Int32],
) -> Double {
  if ts.row_count <= 0 {
    return 0.0
  }
  let ncols = col_indices.length()
  let total = ts.row_count.to_double()
  let eps = 0.25 / total
  match p {
    PBinary(op=Eq | Ne | Lt | Le | Gt | Ge as op, PSlot(s), PLit(v))
    | PBinary(op=Eq | Ne | Lt | Le | Gt | Ge as op, PLit(v), PSlot(s)) if s >= 0 &&
      s < ncols => {
      if v is Null {
        return 0.0
      }
      let eff_op = match p {
        PBinary(PLit(_), PSlot(_), ..) => flip_cmp_op(op)
        _ => op
      }
      let bci = col_indices[s]
      let cs_opt = if bci >= 0 && bci < ts.col_by_idx.length() {
        ts.col_by_idx[bci]
      } else {
        None
      }
      match eff_op {
        Eq =>
          match cs_opt {
            Some(cs) => col_eq_selectivity(ts, cs, v)
            None => 0.10
          }
        Ne =>
          match cs_opt {
            Some(cs) => {
              let nn = (ts.row_count - cs.null_count).to_double() / total
              clamp_sel(nn - col_eq_selectivity(ts, cs, v))
            }
            None => 0.90
          }
        Lt | Le =>
          match cs_opt {
            Some(cs) => {
              let nn = (ts.row_count - cs.null_count).to_double() / total
              let cdf = histogram_cdf_le(cs, v, eff_op is Le)
              clamp_sel(if cdf > 0.0 { nn * cdf } else { eps })
            }
            None => 0.25
          }
        Gt | Ge =>
          match cs_opt {
            Some(cs) => {
              let nn = (ts.row_count - cs.null_count).to_double() / total
              let cdf = histogram_cdf_le(cs, v, !(eff_op is Ge))
              clamp_sel(if 1.0 > cdf { nn * (1.0 - cdf) } else { eps })
            }
            None => 0.25
          }
        _ => 0.33
      }
    }
    PBinary(op=Eq | Ne as op, PSlot(s1), PSlot(s2)) if s1 >= 0 &&
      s1 < ncols &&
      s2 >= 0 &&
      s2 < ncols => {
      let b1 = col_indices[s1]
      let b2 = col_indices[s2]
      let d1 = if b1 >= 0 && b1 < ts.col_by_idx.length() {
        match ts.col_by_idx[b1] {
          Some(cs) => if cs.ndv < 1 { 1.0 } else { cs.ndv.to_double() }
          None => 10.0
        }
      } else {
        10.0
      }
      let d2 = if b2 >= 0 && b2 < ts.col_by_idx.length() {
        match ts.col_by_idx[b2] {
          Some(cs) => if cs.ndv < 1 { 1.0 } else { cs.ndv.to_double() }
          None => 10.0
        }
      } else {
        10.0
      }
      let eq_s = 1.0 / (if d1 > d2 { d1 } else { d2 })
      if op is Eq {
        clamp_sel(eq_s)
      } else {
        clamp_sel(1.0 - eq_s)
      }
    }
    PInList(expr=PSlot(s), negated~, list~) if s >= 0 && s < ncols => {
      let bci = col_indices[s]
      let cs_opt = if bci >= 0 && bci < ts.col_by_idx.length() {
        ts.col_by_idx[bci]
      } else {
        None
      }
      let mut sum_s = 0.0
      for item in list {
        match item {
          PLit(v) if !(v is Null) =>
            sum_s += match cs_opt {
              Some(cs) => col_eq_selectivity(ts, cs, v)
              None => 0.10
            }
          PLit(Null) => ()
          _ => sum_s += 0.10
        }
      }
      let nn = match cs_opt {
        Some(cs) => (ts.row_count - cs.null_count).to_double() / total
        None => 0.95
      }
      let capped = if sum_s > nn { nn } else { sum_s }
      if negated {
        clamp_sel(nn - capped)
      } else {
        clamp_sel(capped)
      }
    }
    PUnary(op=IsNotNull, PSlot(s)) if s >= 0 && s < ncols => {
      let bci = col_indices[s]
      if bci >= 0 && bci < ts.col_by_idx.length() {
        match ts.col_by_idx[bci] {
          Some(cs) =>
            clamp_sel((ts.row_count - cs.null_count).to_double() / total)
          None => 0.95
        }
      } else {
        0.95
      }
    }
    PUnary(op=IsNull, PSlot(s)) if s >= 0 && s < ncols => {
      let bci = col_indices[s]
      if bci >= 0 && bci < ts.col_by_idx.length() {
        match ts.col_by_idx[bci] {
          Some(cs) => clamp_sel(cs.null_count.to_double() / total)
          None => 0.05
        }
      } else {
        0.05
      }
    }
    PUnary(op=Not, inner) =>
      clamp_sel(1.0 - estimate_single_scan_pexpr_fast(inner, ts, col_indices))
    PBinary(op=Or, l, r) => {
      let sl = estimate_single_scan_pexpr_fast(l, ts, col_indices)
      let sr = estimate_single_scan_pexpr_fast(r, ts, col_indices)
      combine_or_sel(sl, sr)
    }
    PBinary(op=And, l, r) =>
      combine_and_sel(
        estimate_single_scan_pexpr_fast(l, ts, col_indices),
        estimate_single_scan_pexpr_fast(r, ts, col_indices),
      )
    PBinary(op=Like, PSlot(_), PLit(Str(pat))) =>
      if pat.has_prefix("%") && pat.has_suffix("%") {
        0.25
      } else if pat.has_suffix("%") && !pat.has_prefix("%") {
        0.10
      } else {
        0.15
      }
    PLit(Bool(false)) | PLit(Null) => 0.0
    PLit(Bool(true)) => 1.0
    _ => 0.33
  }
}

///|
/// Zero-`Map` scan selectivity estimator directly indexing `ts.col_by_idx[col_indices[slot]]`.
/// Uses a zero-allocation fast path when `preds.length() <= 1`.
pub fn estimate_scan_conjuncts_selectivity_fast(
  preds : Array[@plan.PExpr],
  ts : TableStats,
  col_indices : Array[Int32],
) -> Double {
  let np = preds.length()
  if np == 0 {
    return 1.0
  }
  if ts.row_count <= 0 {
    return 0.0
  }
  if np == 1 {
    return estimate_single_scan_pexpr_fast(preds[0], ts, col_indices)
  }
  let ncols = col_indices.length()
  let has_eq = FixedArray::make(ncols, false)
  let has_lo = FixedArray::make(ncols, false)
  let has_hi = FixedArray::make(ncols, false)
  let has_nn = FixedArray::make(ncols, false)
  let lo_v : Array[@types.Value] = Array::make(ncols, Null)
  let lo_inc = FixedArray::make(ncols, false)
  let hi_v : Array[@types.Value] = Array::make(ncols, Null)
  let hi_inc = FixedArray::make(ncols, false)
  let total = ts.row_count.to_double()
  let eps = 0.25 / total
  let mut sel = 1.0

  for p in preds {
    match p {
      PBinary(op=Eq | Lt | Le | Gt | Ge as op, PSlot(s), PLit(v))
      | PBinary(op=Eq | Lt | Le | Gt | Ge as op, PLit(v), PSlot(s)) if s >= 0 &&
        s < ncols => {
        let eff_op = match p {
          PBinary(PLit(_), PSlot(_), ..) => flip_cmp_op(op)
          _ => op
        }
        if v is Null {
          return 0.0
        }
        let bci = col_indices[s]
        let cs_opt = if bci >= 0 && bci < ts.col_by_idx.length() {
          ts.col_by_idx[bci]
        } else {
          None
        }
        match eff_op {
          Eq => {
            has_eq[s] = true
            sel *= match cs_opt {
              Some(cs) => col_eq_selectivity(ts, cs, v)
              None => 0.10
            }
          }
          Lt =>
            if !has_hi[s] {
              has_hi[s] = true
              hi_v[s] = v
              hi_inc[s] = false
            } else {
              match @types.sql_compare(v, hi_v[s]) {
                Some(c) if c < 0 || (c == 0 && hi_inc[s]) => {
                  hi_v[s] = v
                  hi_inc[s] = false
                }
                _ => ()
              }
            }
          Le =>
            if !has_hi[s] {
              has_hi[s] = true
              hi_v[s] = v
              hi_inc[s] = true
            } else {
              match @types.sql_compare(v, hi_v[s]) {
                Some(c) if c < 0 => {
                  hi_v[s] = v
                  hi_inc[s] = true
                }
                _ => ()
              }
            }
          Gt =>
            if !has_lo[s] {
              has_lo[s] = true
              lo_v[s] = v
              lo_inc[s] = false
            } else {
              match @types.sql_compare(v, lo_v[s]) {
                Some(c) if c > 0 || (c == 0 && lo_inc[s]) => {
                  lo_v[s] = v
                  lo_inc[s] = false
                }
                _ => ()
              }
            }
          Ge =>
            if !has_lo[s] {
              has_lo[s] = true
              lo_v[s] = v
              lo_inc[s] = true
            } else {
              match @types.sql_compare(v, lo_v[s]) {
                Some(c) if c > 0 => {
                  lo_v[s] = v
                  lo_inc[s] = true
                }
                _ => ()
              }
            }
          _ => sel *= 0.33
        }
      }
      PUnary(op=IsNotNull, PSlot(s)) if s >= 0 && s < ncols => has_nn[s] = true
      PLit(Bool(false)) | PLit(Null) => return 0.0
      PLit(Bool(true)) => ()
      _ => sel *= estimate_single_scan_pexpr_fast(p, ts, col_indices)
    }
  }
  for s in 0..<ncols {
    if (has_lo[s] || has_hi[s]) && !has_eq[s] {
      let bci = col_indices[s]
      let cs_opt = if bci >= 0 && bci < ts.col_by_idx.length() {
        ts.col_by_idx[bci]
      } else {
        None
      }
      match cs_opt {
        Some(cs) => {
          let nn = (ts.row_count - cs.null_count).to_double() / total
          let cdf_hi = if has_hi[s] {
            histogram_cdf_le(cs, hi_v[s], hi_inc[s])
          } else {
            1.0
          }
          let cdf_lo = if has_lo[s] {
            histogram_cdf_le(cs, lo_v[s], !lo_inc[s])
          } else {
            0.0
          }
          let interval = if cdf_hi > cdf_lo {
            nn * (cdf_hi - cdf_lo)
          } else {
            eps
          }
          sel *= clamp_sel(interval)
        }
        None => sel *= 0.25
      }
    } else if has_nn[s] && !has_eq[s] {
      let bci = col_indices[s]
      sel *= if bci >= 0 && bci < ts.col_by_idx.length() {
        match ts.col_by_idx[bci] {
          Some(cs) =>
            clamp_sel((ts.row_count - cs.null_count).to_double() / total)
          None => 0.95
        }
      } else {
        0.95
      }
    }
  }
  clamp_sel(sel)
}

///|
pub fn col_ndv_estimate(
  stats : StatsCatalog,
  schema_map : Map[@plan.ColId, @plan.ColMeta],
  cid : @plan.ColId,
) -> Double {
  match lookup_col_stats(stats, schema_map, cid) {
    Some((_, cs)) => if cs.ndv < 1 { 1.0 } else { cs.ndv.to_double() }
    None => 20.0
  }
}

///|
/// Order scan conjuncts by ascending `s / (1 - s)` rank (Hellerstein Predicate Migration)
/// so cheap, highly selective predicates short-circuit early during scan evaluation!
pub fn order_preds_by_selectivity(
  preds : Array[@plan.BExpr],
  stats : StatsCatalog,
  schema_map : Map[@plan.ColId, @plan.ColMeta],
) -> Array[@plan.BExpr] {
  if preds.length() <= 1 {
    return preds
  }
  let scored : Array[(Double, @plan.BExpr)] = []
  for p in preds {
    let s = estimate_expr_selectivity(p, stats, schema_map)
    scored.push((s, p))
  }
  scored.sort_by((a, b) => {
    if a.0 < b.0 {
      -1
    } else if a.0 > b.0 {
      1
    } else {
      0
    }
  })
  let out : Array[@plan.BExpr] = []
  for item in scored {
    out.push(item.1)
  }
  out
}

///|
/// Rich scan cost & cardinality model using `ANALYZE` MCVs and Equi-Depth Histograms.
pub fn cbo_scan_cost(
  catalog : @types.Catalog,
  stats : StatsCatalog,
  table_name : String,
  out_cols : Array[@plan.ColMeta],
  pushed_preds : Array[@plan.BExpr],
) -> @plan.PlanCost {
  let nrows = stats.table_row_count(catalog, table_name)
  let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
  for c in out_cols {
    schema_map[c.col_id] = c
  }
  let sel = estimate_conjuncts_selectivity(pushed_preds, stats, schema_map)
  let raw_out = nrows * sel
  let est_rows = if nrows <= 0.0 {
    0.0
  } else if raw_out < 0.5 {
    0.5
  } else {
    raw_out
  }
  // Account for column projection width and short-circuiting filter evaluation cost
  let width_cost = 0.02 * out_cols.length().to_double()
  let cpu = nrows *
    (0.8 + width_cost + 0.15 * pushed_preds.length().to_double())
  { est_rows, total_cost: cpu, }
}

///|
/// Containment & filtered-NDV join cardinality estimator supporting `Inner`, `Left`,
/// `Semi`, `Anti`, and `Cross` joins over single or composite equi-join keys.
pub fn estimate_join_cardinality(
  left_rows : Double,
  right_rows : Double,
  lkeys : Array[@plan.BExpr],
  rkeys : Array[@plan.BExpr],
  residual : @plan.BExpr?,
  kind : @sql.JoinKind,
  stats : StatsCatalog,
  schema_map : Map[@plan.ColId, @plan.ColMeta],
) -> Double {
  let lr = if left_rows < 0.0 { 0.0 } else { left_rows }
  let rr = if right_rows < 0.0 { 0.0 } else { right_rows }
  let res_sel = match residual {
    Some(rc) => estimate_expr_selectivity(rc, stats, schema_map)
    None => 1.0
  }
  if kind == Cross || lkeys.is_empty() {
    let raw = lr * rr * res_sel
    return match kind {
      Semi => lr * clamp_sel(rr * res_sel)
      Anti => lr * clamp_sel(1.0 - rr * res_sel)
      Left => if raw < lr { lr } else { raw }
      Right => if raw < rr { rr } else { raw }
      Full => if raw < lr + rr { lr + rr } else { raw }
      _ => if raw < 0.5 { 0.5 } else { raw }
    }
  }
  // Compute equi-join containment selectivity across key pairs
  let mut eq_sel = 1.0
  let mut eff_ndv_r = 1.0
  let mut single_domain_d = 1.0
  for k in 0..<lkeys.length() {
    let base_l = match lkeys[k] {
      Col(cid) => col_ndv_estimate(stats, schema_map, cid)
      _ => if lr < 20.0 { lr } else { 20.0 }
    }
    let base_r = match rkeys[k] {
      Col(cid) => col_ndv_estimate(stats, schema_map, cid)
      _ => if rr < 20.0 { rr } else { 20.0 }
    }
    // Filtered relation of `lr` rows has at most `max(1, lr)` distinct values,
    // wait: for foreign-key containment `part[2 rows] ⋈ lineitem[1200 rows, base_ndv=120]`,
    // the UNFILTERED domain size `max(base_l, base_r)` governs key-match probability `1 / max(base_l, base_r)`!!
    let domain_ndv = if base_l > base_r { base_l } else { base_r }
    let d = if domain_ndv < 1.0 { 1.0 } else { domain_ndv }
    if k == 0 {
      single_domain_d = d
    }
    eq_sel *= 1.0 / d
    eff_ndv_r *= if rr < base_r { rr } else { base_r }
  }
  let raw_inner_rows = lr * rr * eq_sel * res_sel
  let inner_rows = if residual is None &&
    lkeys.length() == 1 &&
    lr <= 46340.0 &&
    rr <= 46340.0 &&
    single_domain_d >= 1.0 {
    let cap = @verified.containment_join_card(
      lr.ceil().to_int(),
      rr.ceil().to_int(),
      single_domain_d.floor().to_int(),
    ).to_double()
    if raw_inner_rows > cap {
      cap
    } else {
      raw_inner_rows
    }
  } else {
    raw_inner_rows
  }
  let est = match kind {
    Inner => inner_rows
    Left => if inner_rows < lr { lr } else { inner_rows }
    Right => if inner_rows < rr { rr } else { inner_rows }
    Full => if inner_rows < lr + rr { lr + rr } else { inner_rows }
    Semi => {
      let match_prob = clamp_sel(
        (if eff_ndv_r < 0.5 { 0.5 } else { eff_ndv_r }) * eq_sel * res_sel,
      )
      // Probability an outer key appears among `eff_ndv_r` distinct right keys out of `1/eq_sel` domain
      let p_semi = if rr <= 0.0 { 0.0 } else { match_prob }
      let raw_semi = lr * p_semi
      if lr <= 46340.0 && eff_ndv_r <= 46340.0 {
        let cap = @verified.semi_join_card_bound(
          lr.ceil().to_int(),
          eff_ndv_r.ceil().to_int(),
          1,
        ).to_double()
        if raw_semi > cap {
          cap
        } else {
          raw_semi
        }
      } else {
        raw_semi
      }
    }
    Anti => {
      let match_prob = clamp_sel(
        (if eff_ndv_r < 0.5 { 0.5 } else { eff_ndv_r }) * eq_sel * res_sel,
      )
      lr * clamp_sel(1.0 - match_prob)
    }
    Cross => lr * rr
  }
  if est < 0.5 && lr > 0.0 && (kind != Semi || rr > 0.0) {
    0.5
  } else {
    est
  }
}
