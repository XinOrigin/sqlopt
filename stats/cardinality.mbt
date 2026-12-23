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
fn value_sql_cmp_fast(a : @types.Value, b : @types.Value) -> Int32? {
  match (a, b) {
    (Int(x), Int(y)) => Some(if x < y { -1 } else if x > y { 1 } else { 0 })
    (Str(x), Str(y)) => Some(x.lexical_compare(y))
    (Bool(x), Bool(y)) =>
      Some(if x == y { 0 } else if !x && y { -1 } else { 1 })
    (Float(x), Float(y)) =>
      if x.is_nan() || y.is_nan() {
        None
      } else {
        Some(if x < y { -1 } else if x > y { 1 } else { 0 })
      }
    (Int(x), Float(y)) =>
      if y.is_nan() {
        None
      } else {
        let xf = x.to_double()
        Some(if xf < y { -1 } else if xf > y { 1 } else { 0 })
      }
    (Float(x), Int(y)) =>
      if x.is_nan() {
        None
      } else {
        let yf = y.to_double()
        Some(if x < yf { -1 } else if x > yf { 1 } else { 0 })
      }
    _ => @types.sql_compare(a, b)
  }
}

///|
fn value_sql_eq_fast(a : @types.Value, b : @types.Value) -> Bool {
  match (a, b) {
    (Int(x), Int(y)) => x == y
    (Str(x), Str(y)) => x == y
    (Bool(x), Bool(y)) => x == y
    (Float(x), Float(y)) => !x.is_nan() && !y.is_nan() && x == y
    (Int(x), Float(y)) => !y.is_nan() && x.to_double() == y
    (Float(x), Int(y)) => !x.is_nan() && x == y.to_double()
    _ => false
  }
}

///|
fn bool_cmp(a : Bool, b : Bool) -> Int32 {
  if a == b {
    0
  } else if !a && b {
    -1
  } else {
    1
  }
}

///|
fn histogram_cdf_le_generic(
  h : Array[@types.Value],
  val : @types.Value,
  inclusive : Bool,
) -> Double {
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
fn hist_cdf_le_int(
  h : Array[@types.Value],
  v : Int32,
  inclusive : Bool,
  orig_val : @types.Value,
) -> Double {
  let m = h.length()
  let h0 = match h[0] {
    Int(x) => x
    _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
  }
  let hlast = match h[m - 1] {
    Int(x) => x
    _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
  }
  if v < h0 || (v == h0 && !inclusive) {
    return 0.0
  }
  if v > hlast || (v == hlast && inclusive) {
    return 1.0
  }
  let nbuckets = m - 1
  let mut full_below = 0.0
  let mut partial = 0.0
  for b in 0..<nbuckets {
    let lo = match h[b] {
      Int(x) => x
      _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
    }
    let hi = match h[b + 1] {
      Int(x) => x
      _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
    }
    if v > hi || (v == hi && inclusive) {
      full_below += 1.0
    } else {
      if v > lo || (v == lo && inclusive) {
        let frac = if hi > lo {
          clamp_sel(
            (v.to_double() - lo.to_double()) / (hi.to_double() - lo.to_double()),
          )
        } else if inclusive {
          1.0
        } else {
          0.0
        }
        partial = frac
      }
      break
    }
  }
  clamp_sel((full_below + partial) / nbuckets.to_double())
}

///|
fn hist_cdf_le_float(
  h : Array[@types.Value],
  v : Double,
  inclusive : Bool,
  orig_val : @types.Value,
) -> Double {
  let m = h.length()
  let h0 = match h[0] {
    Float(x) =>
      if x.is_nan() {
        return histogram_cdf_le_generic(h, orig_val, inclusive)
      } else {
        x
      }
    _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
  }
  let hlast = match h[m - 1] {
    Float(x) =>
      if x.is_nan() {
        return histogram_cdf_le_generic(h, orig_val, inclusive)
      } else {
        x
      }
    _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
  }
  if v < h0 || (v == h0 && !inclusive) {
    return 0.0
  }
  if v > hlast || (v == hlast && inclusive) {
    return 1.0
  }
  let nbuckets = m - 1
  let mut full_below = 0.0
  let mut partial = 0.0
  for b in 0..<nbuckets {
    let lo = match h[b] {
      Float(x) =>
        if x.is_nan() {
          return histogram_cdf_le_generic(h, orig_val, inclusive)
        } else {
          x
        }
      _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
    }
    let hi = match h[b + 1] {
      Float(x) =>
        if x.is_nan() {
          return histogram_cdf_le_generic(h, orig_val, inclusive)
        } else {
          x
        }
      _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
    }
    if v > hi || (v == hi && inclusive) {
      full_below += 1.0
    } else {
      if v > lo || (v == lo && inclusive) {
        let frac = if hi > lo {
          clamp_sel((v - lo) / (hi - lo))
        } else if inclusive {
          1.0
        } else {
          0.0
        }
        partial = frac
      }
      break
    }
  }
  clamp_sel((full_below + partial) / nbuckets.to_double())
}

///|
fn hist_cdf_le_float_int(
  h : Array[@types.Value],
  v : Double,
  inclusive : Bool,
  orig_val : @types.Value,
) -> Double {
  let m = h.length()
  let h0 = match h[0] {
    Int(x) => x.to_double()
    _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
  }
  let hlast = match h[m - 1] {
    Int(x) => x.to_double()
    _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
  }
  if v < h0 || (v == h0 && !inclusive) {
    return 0.0
  }
  if v > hlast || (v == hlast && inclusive) {
    return 1.0
  }
  let nbuckets = m - 1
  let mut full_below = 0.0
  let mut partial = 0.0
  for b in 0..<nbuckets {
    let lo = match h[b] {
      Int(x) => x.to_double()
      _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
    }
    let hi = match h[b + 1] {
      Int(x) => x.to_double()
      _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
    }
    if v > hi || (v == hi && inclusive) {
      full_below += 1.0
    } else {
      if v > lo || (v == lo && inclusive) {
        let frac = if hi > lo {
          clamp_sel((v - lo) / (hi - lo))
        } else if inclusive {
          1.0
        } else {
          0.0
        }
        partial = frac
      }
      break
    }
  }
  clamp_sel((full_below + partial) / nbuckets.to_double())
}

///|
fn hist_cdf_le_str(
  h : Array[@types.Value],
  v : String,
  inclusive : Bool,
  orig_val : @types.Value,
) -> Double {
  let m = h.length()
  let h0 = match h[0] {
    Str(x) => x
    _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
  }
  let hlast = match h[m - 1] {
    Str(x) => x
    _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
  }
  let c0 = v.lexical_compare(h0)
  if c0 < 0 || (c0 == 0 && !inclusive) {
    return 0.0
  }
  let clast = v.lexical_compare(hlast)
  if clast > 0 || (clast == 0 && inclusive) {
    return 1.0
  }
  let nbuckets = m - 1
  let mut full_below = 0.0
  let mut partial = 0.0
  for b in 0..<nbuckets {
    let lo = match h[b] {
      Str(x) => x
      _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
    }
    let hi = match h[b + 1] {
      Str(x) => x
      _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
    }
    let chi = v.lexical_compare(hi)
    if chi > 0 || (chi == 0 && inclusive) {
      full_below += 1.0
    } else {
      let clo = v.lexical_compare(lo)
      if clo > 0 || (clo == 0 && inclusive) {
        partial = 0.5
      }
      break
    }
  }
  clamp_sel((full_below + partial) / nbuckets.to_double())
}

///|
fn hist_cdf_le_bool(
  h : Array[@types.Value],
  v : Bool,
  inclusive : Bool,
  orig_val : @types.Value,
) -> Double {
  let m = h.length()
  let h0 = match h[0] {
    Bool(x) => x
    _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
  }
  let hlast = match h[m - 1] {
    Bool(x) => x
    _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
  }
  let c0 = bool_cmp(v, h0)
  if c0 < 0 || (c0 == 0 && !inclusive) {
    return 0.0
  }
  let clast = bool_cmp(v, hlast)
  if clast > 0 || (clast == 0 && inclusive) {
    return 1.0
  }
  let nbuckets = m - 1
  let mut full_below = 0.0
  let mut partial = 0.0
  for b in 0..<nbuckets {
    let lo = match h[b] {
      Bool(x) => x
      _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
    }
    let hi = match h[b + 1] {
      Bool(x) => x
      _ => return histogram_cdf_le_generic(h, orig_val, inclusive)
    }
    let chi = bool_cmp(v, hi)
    if chi > 0 || (chi == 0 && inclusive) {
      full_below += 1.0
    } else {
      let clo = bool_cmp(v, lo)
      if clo > 0 || (clo == 0 && inclusive) {
        partial = 0.5
      }
      break
    }
  }
  clamp_sel((full_below + partial) / nbuckets.to_double())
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
  match (val, h[0]) {
    (Int(v), Int(_)) => hist_cdf_le_int(h, v, inclusive, val)
    (Float(v), Float(_)) =>
      if v.is_nan() {
        0.33
      } else {
        hist_cdf_le_float(h, v, inclusive, val)
      }
    (Str(v), Str(_)) => hist_cdf_le_str(h, v, inclusive, val)
    (Bool(v), Bool(_)) => hist_cdf_le_bool(h, v, inclusive, val)
    (Int(v), Float(_)) => hist_cdf_le_float(h, v.to_double(), inclusive, val)
    (Float(v), Int(_)) =>
      if v.is_nan() {
        0.33
      } else {
        hist_cdf_le_float_int(h, v, inclusive, val)
      }
    _ => histogram_cdf_le_generic(h, val, inclusive)
  }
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
      match value_sql_cmp_fast(val, mn) {
        Some(c) if c < 0 => return eps
        _ => ()
      }
      match value_sql_cmp_fast(val, mx) {
        Some(c) if c > 0 => return eps
        _ => ()
      }
    }
    _ => return eps
  }
  let mut mcv_sum = 0
  for entry in cs.mcv {
    if value_sql_eq_fast(entry.0, val) {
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
      let ts_opt = match stats.tables.get(meta.base_table) {
        Some(ts) => Some(ts)
        None => stats.tables.get(meta.base_table.to_lower())
      }
      match ts_opt {
        Some(ts) =>
          match ts.columns.get(meta.base_col) {
            Some(cs) => Some((ts, cs))
            None =>
              match ts.columns.get(meta.base_col.to_lower()) {
                Some(cs) => Some((ts, cs))
                None => None
              }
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
fn find_col_id_index(cids : Array[@plan.ColId], cid : @plan.ColId) -> Int32 {
  for i in 0..<cids.length() {
    if cids[i] == cid {
      return i
    }
  }
  -1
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
  let range_cids : Array[@plan.ColId] = []
  let range_lo_v : Array[@types.Value] = []
  let range_lo_inc : Array[Bool] = []
  let range_hi_v : Array[@types.Value] = []
  let range_hi_inc : Array[Bool] = []
  let others : Array[@plan.BExpr] = []
  let eq_cids : Array[@plan.ColId] = []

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
        if find_col_id_index(eq_cids, cid) < 0 {
          eq_cids.push(cid)
        }
        others.push(p)
      }
      Some((cid, Lt, v)) => {
        let idx = find_col_id_index(range_cids, cid)
        if idx < 0 {
          range_cids.push(cid)
          range_lo_v.push(Null)
          range_lo_inc.push(false)
          range_hi_v.push(v)
          range_hi_inc.push(false)
        } else {
          let old_v = range_hi_v[idx]
          if old_v is Null {
            range_hi_v[idx] = v
            range_hi_inc[idx] = false
          } else {
            match value_sql_cmp_fast(v, old_v) {
              Some(c) if c < 0 || (c == 0 && range_hi_inc[idx]) => {
                range_hi_v[idx] = v
                range_hi_inc[idx] = false
              }
              _ => ()
            }
          }
        }
      }
      Some((cid, Le, v)) => {
        let idx = find_col_id_index(range_cids, cid)
        if idx < 0 {
          range_cids.push(cid)
          range_lo_v.push(Null)
          range_lo_inc.push(false)
          range_hi_v.push(v)
          range_hi_inc.push(true)
        } else {
          let old_v = range_hi_v[idx]
          if old_v is Null {
            range_hi_v[idx] = v
            range_hi_inc[idx] = true
          } else {
            match value_sql_cmp_fast(v, old_v) {
              Some(c) if c < 0 => {
                range_hi_v[idx] = v
                range_hi_inc[idx] = true
              }
              _ => ()
            }
          }
        }
      }
      Some((cid, Gt, v)) => {
        let idx = find_col_id_index(range_cids, cid)
        if idx < 0 {
          range_cids.push(cid)
          range_lo_v.push(v)
          range_lo_inc.push(false)
          range_hi_v.push(Null)
          range_hi_inc.push(false)
        } else {
          let old_v = range_lo_v[idx]
          if old_v is Null {
            range_lo_v[idx] = v
            range_lo_inc[idx] = false
          } else {
            match value_sql_cmp_fast(v, old_v) {
              Some(c) if c > 0 || (c == 0 && range_lo_inc[idx]) => {
                range_lo_v[idx] = v
                range_lo_inc[idx] = false
              }
              _ => ()
            }
          }
        }
      }
      Some((cid, Ge, v)) => {
        let idx = find_col_id_index(range_cids, cid)
        if idx < 0 {
          range_cids.push(cid)
          range_lo_v.push(v)
          range_lo_inc.push(true)
          range_hi_v.push(Null)
          range_hi_inc.push(false)
        } else {
          let old_v = range_lo_v[idx]
          if old_v is Null {
            range_lo_v[idx] = v
            range_lo_inc[idx] = true
          } else {
            match value_sql_cmp_fast(v, old_v) {
              Some(c) if c > 0 => {
                range_lo_v[idx] = v
                range_lo_inc[idx] = true
              }
              _ => ()
            }
          }
        }
      }
      _ => others.push(p)
    }
  }

  let mut sel = 1.0
  for p in others {
    match p {
      Unary(op=IsNotNull, Col(cid)) if find_col_id_index(eq_cids, cid) >= 0 ||
        find_col_id_index(range_cids, cid) >= 0 => ()
      _ => sel *= estimate_expr_selectivity(p, stats, schema_map)
    }
  }

  for idx in 0..<range_cids.length() {
    let cid = range_cids[idx]
    if find_col_id_index(eq_cids, cid) >= 0 {
      continue
    }
    match lookup_col_stats(stats, schema_map, cid) {
      Some((ts, cs)) =>
        if ts.row_count <= 0 {
          sel = 0.0
        } else {
          let total = ts.row_count.to_double()
          let non_null_frac = (ts.row_count - cs.null_count).to_double() / total
          let cdf_hi = if range_hi_v[idx] is Null {
            1.0
          } else {
            histogram_cdf_le(cs, range_hi_v[idx], range_hi_inc[idx])
          }
          let cdf_lo = if range_lo_v[idx] is Null {
            0.0
          } else {
            histogram_cdf_le(cs, range_lo_v[idx], !range_lo_inc[idx])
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
fn estimate_single_scan_pexpr_core(
  p : @plan.PExpr,
  ts : TableStats,
  col_indices : Array[Int32],
  cdf_out : FixedArray[Double]?,
  cdf_idx : Int32,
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
              match cdf_out {
                Some(arr) => arr[cdf_idx] = cdf
                None => ()
              }
              clamp_sel(if cdf > 0.0 { nn * cdf } else { eps })
            }
            None => 0.25
          }
        Gt | Ge =>
          match cs_opt {
            Some(cs) => {
              let nn = (ts.row_count - cs.null_count).to_double() / total
              let cdf = histogram_cdf_le(cs, v, !(eff_op is Ge))
              match cdf_out {
                Some(arr) => arr[cdf_idx] = cdf
                None => ()
              }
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
/// Zero-allocation single-`PExpr` scan selectivity estimator over `ts.col_by_idx`.
pub fn estimate_single_scan_pexpr_fast(
  p : @plan.PExpr,
  ts : TableStats,
  col_indices : Array[Int32],
) -> Double {
  estimate_single_scan_pexpr_core(p, ts, col_indices, None, 0)
}

///|
/// Single-`PExpr` scan selectivity estimator that also records the raw histogram
/// CDF for range predicates into `cdf_out[cdf_idx]` (left at `-1.0` otherwise).
pub fn estimate_single_scan_pexpr_fast_cdf(
  p : @plan.PExpr,
  ts : TableStats,
  col_indices : Array[Int32],
  cdf_out : FixedArray[Double],
  cdf_idx : Int32,
) -> Double {
  estimate_single_scan_pexpr_core(p, ts, col_indices, Some(cdf_out), cdf_idx)
}

///|
fn estimate_scan_conjuncts_selectivity_fast_wide(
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
              match value_sql_cmp_fast(v, hi_v[s]) {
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
              match value_sql_cmp_fast(v, hi_v[s]) {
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
              match value_sql_cmp_fast(v, lo_v[s]) {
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
              match value_sql_cmp_fast(v, lo_v[s]) {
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
/// Zero-`Map` scan selectivity estimator directly indexing `ts.col_by_idx[col_indices[slot]]`.
/// Uses a zero-allocation fast path when `preds.length() <= 1`, and a bitmask/lazy-array
/// path for `ncols <= 64`. Optional `pre_sels`/`pre_cdfs` reuse per-predicate selectivity
/// and raw histogram CDF values already computed for predicate ordering.
pub fn estimate_scan_conjuncts_selectivity_fast(
  preds : Array[@plan.PExpr],
  ts : TableStats,
  col_indices : Array[Int32],
  pre_sels~ : FixedArray[Double]? = None,
  pre_cdfs~ : FixedArray[Double]? = None,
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
  if ncols > 64 {
    return estimate_scan_conjuncts_selectivity_fast_wide(preds, ts, col_indices)
  }
  let total = ts.row_count.to_double()
  let eps = 0.25 / total
  let mut sel = 1.0
  let mut eq_mask = 0UL
  let mut lo_mask = 0UL
  let mut hi_mask = 0UL
  let mut nn_mask = 0UL
  let mut lo_inc_mask = 0UL
  let mut hi_inc_mask = 0UL
  let mut lo_v : FixedArray[@types.Value]? = None
  let mut hi_v : FixedArray[@types.Value]? = None
  let mut lo_cdf : FixedArray[Double]? = None
  let mut hi_cdf : FixedArray[Double]? = None
  let has_pre_cdfs = pre_cdfs is Some(_)
  let mut pi = 0

  for p in preds {
    let pre_sel = match pre_sels {
      Some(arr) => if pi < arr.length() { arr[pi] } else { -1.0 }
      None => -1.0
    }
    let pre_cdf = match pre_cdfs {
      Some(arr) => if pi < arr.length() { arr[pi] } else { -1.0 }
      None => -1.0
    }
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
        let bit = 1UL << s
        match eff_op {
          Eq => {
            eq_mask = eq_mask | bit
            sel *= if pre_sel >= 0.0 {
              pre_sel
            } else {
              match cs_opt {
                Some(cs) => col_eq_selectivity(ts, cs, v)
                None => 0.10
              }
            }
          }
          Lt => {
            let hv = match hi_v {
              Some(a) => a
              None => {
                let a = FixedArray::make(ncols, @types.Value::Null)
                hi_v = Some(a)
                a
              }
            }
            let hc = match hi_cdf {
              Some(a) => a
              None => {
                let a = FixedArray::make(ncols, 0.0)
                hi_cdf = Some(a)
                a
              }
            }
            if (hi_mask & bit) == 0UL {
              hi_mask = hi_mask | bit
              hv[s] = v
              hi_inc_mask = hi_inc_mask & bit.lnot()
              if has_pre_cdfs {
                hc[s] = pre_cdf
              }
            } else {
              match value_sql_cmp_fast(v, hv[s]) {
                Some(c) if c < 0 || (c == 0 && (hi_inc_mask & bit) != 0UL) => {
                  hv[s] = v
                  hi_inc_mask = hi_inc_mask & bit.lnot()
                  if has_pre_cdfs {
                    hc[s] = pre_cdf
                  }
                }
                _ => ()
              }
            }
          }
          Le => {
            let hv = match hi_v {
              Some(a) => a
              None => {
                let a = FixedArray::make(ncols, @types.Value::Null)
                hi_v = Some(a)
                a
              }
            }
            let hc = match hi_cdf {
              Some(a) => a
              None => {
                let a = FixedArray::make(ncols, 0.0)
                hi_cdf = Some(a)
                a
              }
            }
            if (hi_mask & bit) == 0UL {
              hi_mask = hi_mask | bit
              hv[s] = v
              hi_inc_mask = hi_inc_mask | bit
              if has_pre_cdfs {
                hc[s] = pre_cdf
              }
            } else {
              match value_sql_cmp_fast(v, hv[s]) {
                Some(c) if c < 0 => {
                  hv[s] = v
                  hi_inc_mask = hi_inc_mask | bit
                  if has_pre_cdfs {
                    hc[s] = pre_cdf
                  }
                }
                _ => ()
              }
            }
          }
          Gt => {
            let lv = match lo_v {
              Some(a) => a
              None => {
                let a = FixedArray::make(ncols, @types.Value::Null)
                lo_v = Some(a)
                a
              }
            }
            let lc = match lo_cdf {
              Some(a) => a
              None => {
                let a = FixedArray::make(ncols, 0.0)
                lo_cdf = Some(a)
                a
              }
            }
            if (lo_mask & bit) == 0UL {
              lo_mask = lo_mask | bit
              lv[s] = v
              lo_inc_mask = lo_inc_mask & bit.lnot()
              if has_pre_cdfs {
                lc[s] = pre_cdf
              }
            } else {
              match value_sql_cmp_fast(v, lv[s]) {
                Some(c) if c > 0 || (c == 0 && (lo_inc_mask & bit) != 0UL) => {
                  lv[s] = v
                  lo_inc_mask = lo_inc_mask & bit.lnot()
                  if has_pre_cdfs {
                    lc[s] = pre_cdf
                  }
                }
                _ => ()
              }
            }
          }
          Ge => {
            let lv = match lo_v {
              Some(a) => a
              None => {
                let a = FixedArray::make(ncols, @types.Value::Null)
                lo_v = Some(a)
                a
              }
            }
            let lc = match lo_cdf {
              Some(a) => a
              None => {
                let a = FixedArray::make(ncols, 0.0)
                lo_cdf = Some(a)
                a
              }
            }
            if (lo_mask & bit) == 0UL {
              lo_mask = lo_mask | bit
              lv[s] = v
              lo_inc_mask = lo_inc_mask | bit
              if has_pre_cdfs {
                lc[s] = pre_cdf
              }
            } else {
              match value_sql_cmp_fast(v, lv[s]) {
                Some(c) if c > 0 => {
                  lv[s] = v
                  lo_inc_mask = lo_inc_mask | bit
                  if has_pre_cdfs {
                    lc[s] = pre_cdf
                  }
                }
                _ => ()
              }
            }
          }
          _ => sel *= 0.33
        }
      }
      PUnary(op=IsNotNull, PSlot(s)) if s >= 0 && s < ncols =>
        nn_mask = nn_mask | (1UL << s)
      PLit(Bool(false)) | PLit(Null) => return 0.0
      PLit(Bool(true)) => ()
      _ =>
        sel *= if pre_sel >= 0.0 {
          pre_sel
        } else {
          estimate_single_scan_pexpr_fast(p, ts, col_indices)
        }
    }
    pi += 1
  }

  for s in 0..<ncols {
    let bit = 1UL << s
    let has_eq = (eq_mask & bit) != 0UL
    let has_range = ((lo_mask | hi_mask) & bit) != 0UL
    if has_range && !has_eq {
      let bci = col_indices[s]
      let cs_opt = if bci >= 0 && bci < ts.col_by_idx.length() {
        ts.col_by_idx[bci]
      } else {
        None
      }
      match cs_opt {
        Some(cs) => {
          let nn = (ts.row_count - cs.null_count).to_double() / total
          let cdf_hi = if (hi_mask & bit) != 0UL {
            let cached = match hi_cdf {
              Some(a) => a[s]
              None => -1.0
            }
            if has_pre_cdfs && cached >= 0.0 {
              cached
            } else {
              let hv = match hi_v {
                Some(a) => a
                None => FixedArray::make(ncols, @types.Value::Null)
              }
              histogram_cdf_le(cs, hv[s], (hi_inc_mask & bit) != 0UL)
            }
          } else {
            1.0
          }
          let cdf_lo = if (lo_mask & bit) != 0UL {
            let cached = match lo_cdf {
              Some(a) => a[s]
              None => -1.0
            }
            if has_pre_cdfs && cached >= 0.0 {
              cached
            } else {
              let lv = match lo_v {
                Some(a) => a
                None => FixedArray::make(ncols, @types.Value::Null)
              }
              histogram_cdf_le(cs, lv[s], (lo_inc_mask & bit) == 0UL)
            }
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
    } else if (nn_mask & bit) != 0UL && !has_eq {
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
