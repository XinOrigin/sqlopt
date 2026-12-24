///|
/// Physical Plan Executor (Row-oriented reference & physical operators).

///|
priv struct AggState {
  func : @sql.AggFunc
  distinct : Bool
  mut count : Int32
  mut sum_int : Int64
  mut sum_float : Double
  mut is_float : Bool
  mut has_val : Bool
  mut min_val : @types.Value
  mut max_val : @types.Value
  seen_distinct : Array[@types.Value]
}

///|
fn AggState::new(spec : @plan.PAggSpec) -> AggState {
  {
    func: spec.func,
    distinct: spec.distinct,
    count: 0,
    sum_int: 0L,
    sum_float: 0.0,
    is_float: false,
    has_val: false,
    min_val: Null,
    max_val: Null,
    seen_distinct: [],
  }
}

///|
fn AggState::update(self : AggState, val : @types.Value) -> Unit {
  if self.func == CountStar {
    self.count += 1
    return
  }
  if val is Null {
    return
  }
  if self.distinct {
    for prev in self.seen_distinct {
      if @types.value_equiv(prev, val) {
        return
      }
    }
    self.seen_distinct.push(val)
  }
  self.count += 1
  match self.func {
    CountStar | Count => ()
    Sum | Avg => {
      match val {
        Int(v) =>
          if self.is_float {
            self.sum_float += v.to_double()
          } else {
            self.sum_int += v.to_int64()
          }
        Float(v) => {
          if !self.is_float {
            self.sum_float = self.sum_int.to_double()
            self.is_float = true
          }
          self.sum_float += v
        }
        _ => ()
      }
      self.has_val = true
    }
    Min =>
      if !self.has_val {
        self.min_val = val
        self.has_val = true
      } else {
        match @types.sql_compare(val, self.min_val) {
          Some(c) if c < 0 => self.min_val = val
          _ => ()
        }
      }
    Max =>
      if !self.has_val {
        self.max_val = val
        self.has_val = true
      } else {
        match @types.sql_compare(val, self.max_val) {
          Some(c) if c > 0 => self.max_val = val
          _ => ()
        }
      }
  }
}

///|
fn AggState::finalize(self : AggState) -> @types.Value {
  match self.func {
    CountStar | Count => Int(self.count)
    Sum =>
      if !self.has_val {
        Null
      } else if self.is_float {
        Float(self.sum_float)
      } else {
        Int(self.sum_int.to_int())
      }
    Avg =>
      if self.count == 0 || !self.has_val {
        Null
      } else {
        let total = if self.is_float {
          self.sum_float
        } else {
          self.sum_int.to_double()
        }
        Float(total / self.count.to_double())
      }
    Min => if self.has_val { self.min_val } else { Null }
    Max => if self.has_val { self.max_val } else { Null }
  }
}

///|
fn window_func_to_agg(func : @sql.WindowFunc) -> @sql.AggFunc {
  match func {
    Sum => Sum
    Avg => Avg
    Count => Count
    CountStar => CountStar
    RowNumber | Rank => CountStar
  }
}

///|
fn concat_rows(
  lrow : Array[@types.Value],
  rrow : Array[@types.Value],
) -> Array[@types.Value] {
  let out = Array::make(lrow.length() + rrow.length(), @types.Value::Null)
  for i in 0..<lrow.length() {
    out[i] = lrow[i]
  }
  let base = lrow.length()
  for j in 0..<rrow.length() {
    out[base + j] = rrow[j]
  }
  out
}

///|
fn pad_right_nulls(
  lrow : Array[@types.Value],
  right_arity : Int32,
) -> Array[@types.Value] {
  let out = Array::make(lrow.length() + right_arity, @types.Value::Null)
  for i in 0..<lrow.length() {
    out[i] = lrow[i]
  }
  out
}

///|
fn hash_tuple_keys(keys : Array[@types.Value]) -> UInt32 {
  let mut h = 0x811c9dc5U
  for v in keys {
    h = @types.hash_combine_u32(h, @types.value_hash(v))
  }
  h
}

///|
fn join_keys_have_null(keys : Array[@types.Value]) -> Bool {
  for v in keys {
    if v is Null {
      return true
    }
  }
  false
}

///|
fn join_keys_sql_eq(a : Array[@types.Value], b : Array[@types.Value]) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i in 0..<a.length() {
    if @types.sql_eq(a[i], b[i]) != True {
      return false
    }
  }
  true
}

///|
fn group_keys_equiv(a : Array[@types.Value], b : Array[@types.Value]) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i in 0..<a.length() {
    if !@types.exact_key_equiv(a[i], b[i]) {
      return false
    }
  }
  true
}

///|
fn eval_key_list(
  exprs : Array[@plan.PExpr],
  row : Array[@types.Value],
  outer_env : Map[@plan.ColId, @types.Value],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Array[@types.Value] raise @types.SqlOptError {
  let out = Array::make(exprs.length(), @types.Value::Null)
  for i in 0..<exprs.length() {
    out[i] = eval_pexpr(exprs[i], row, outer_env, catalog, stats)
  }
  out
}

///|
/// Dynamic build-side Min/Max + 64-bit integer Bloom filter pushed into probe scans (`O3_DPhypCBO`+).
priv struct RuntimeJoinFilter {
  min_val : @types.Value
  max_val : @types.Value
  domain_tag : Int32
  int_bloom : UInt64
  lead_keys : Array[@types.Value]
}

///|
fn value_domain_tag(v : @types.Value) -> Int32 {
  match v {
    Int(_) | Float(_) => 1
    Str(_) => 2
    Bool(_) => 3
    Null => 0
  }
}

///|
fn int_bloom_bit(x : Int32) -> UInt64 {
  let mixed = (x.reinterpret_as_uint() ^ (x.reinterpret_as_uint() >> 16)) *
    0x9e3779b1U
  1UL << (mixed & 63U).reinterpret_as_int()
}

///|
fn build_runtime_join_filter(
  lead_keys : Array[@types.Value],
) -> RuntimeJoinFilter {
  let first = lead_keys[0]
  let mut min_v = first
  let mut max_v = first
  let mut dtag = value_domain_tag(first)
  let mut bloom = 0UL
  for kv in lead_keys {
    let kt = value_domain_tag(kv)
    if kt != dtag {
      dtag = 0
    } else if dtag != 0 {
      match @types.sql_compare(kv, min_v) {
        Some(c) if c < 0 => min_v = kv
        _ => ()
      }
      match @types.sql_compare(kv, max_v) {
        Some(c) if c > 0 => max_v = kv
        _ => ()
      }
    }
    match kv {
      Int(x) => bloom = bloom | int_bloom_bit(x)
      Float(f) =>
        if f >= -2147483648.0 && f <= 2147483647.0 && f.round() == f {
          bloom = bloom | int_bloom_bit(f.to_int())
        }
      _ => ()
    }
  }
  {
    min_val: min_v,
    max_val: max_v,
    domain_tag: dtag,
    int_bloom: bloom,
    lead_keys,
  }
}

///|
fn rf_may_match(rf : RuntimeJoinFilter, kv : @types.Value) -> Bool {
  if kv is Null {
    return false
  }
  match kv {
    Int(x) => if (rf.int_bloom & int_bloom_bit(x)) == 0UL { return false }
    Float(f) =>
      if f >= -2147483648.0 &&
        f <= 2147483647.0 &&
        f.round() == f &&
        (rf.int_bloom & int_bloom_bit(f.to_int())) == 0UL {
        return false
      }
    _ => ()
  }
  if rf.domain_tag != 0 {
    if value_domain_tag(kv) != rf.domain_tag {
      return false
    }
    match @types.sql_compare(kv, rf.min_val) {
      Some(c) if c < 0 => return false
      None => return false
      _ => ()
    }
    match @types.sql_compare(kv, rf.max_val) {
      Some(c) if c > 0 => return false
      None => return false
      _ => ()
    }
  }
  true
}

///|
fn lower_bound_rows(
  rows : Array[Array[@types.Value]],
  lo_init : Int32,
  hi_init : Int32,
  col_idx : Int32,
  bound_val : @types.Value,
  inclusive : Bool,
) -> Int32 {
  let mut lo = lo_init
  let mut hi = hi_init
  while lo < hi {
    let mid = lo + (hi - lo) / 2
    let cmp = match @types.sql_compare(rows[mid][col_idx], bound_val) {
      Some(c) => c
      None => 0
    }
    let ok = if inclusive { cmp >= 0 } else { cmp > 0 }
    if ok {
      hi = mid
    } else {
      lo = mid + 1
    }
  }
  lo
}

///|
fn upper_bound_rows(
  rows : Array[Array[@types.Value]],
  lo_init : Int32,
  hi_init : Int32,
  col_idx : Int32,
  bound_val : @types.Value,
  inclusive : Bool,
) -> Int32 {
  let mut lo = lo_init
  let mut hi = hi_init
  while lo < hi {
    let mid = lo + (hi - lo) / 2
    let cmp = match @types.sql_compare(rows[mid][col_idx], bound_val) {
      Some(c) => c
      None => 0
    }
    let past = if inclusive { cmp > 0 } else { cmp >= 0 }
    if past {
      hi = mid
    } else {
      lo = mid + 1
    }
  }
  lo
}

///|
fn compute_scan_bounds(
  tbl : @types.Table,
  scan_range : @plan.ClusteredScanRange?,
) -> (Int32, Int32) {
  let rows = tbl.rows
  let mut start = 0
  let mut end = rows.length()
  match scan_range {
    Some(sr) => {
      let ct = tbl.ensure_col_store()
      if sr.base_col >= 0 &&
        sr.base_col < ct.sorted_asc.length() &&
        ct.sorted_asc[sr.base_col] {
        match sr.lo {
          Some((lv, inc)) =>
            start = lower_bound_rows(rows, start, end, sr.base_col, lv, inc)
          None => ()
        }
        match sr.hi {
          Some((hv, inc)) =>
            end = upper_bound_rows(rows, start, end, sr.base_col, hv, inc)
          None => ()
        }
      }
    }
    None => ()
  }
  (start, end)
}

///|
fn exec_probe_with_rf(
  plan : @plan.PhysicalPlan,
  rf : RuntimeJoinFilter,
  probe_key0 : @plan.PExpr,
  outer_env : Map[@plan.ColId, @types.Value],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Array[Array[@types.Value]] raise @types.SqlOptError {
  match (plan, probe_key0) {
    (
      PSeqScan(table_name~, col_indices~, pushed_preds~, scan_range~, ..),
      PSlot(k_slot),
    ) =>
      if k_slot >= 0 && k_slot < col_indices.length() {
        let tbl = match catalog.get_table(table_name) {
          Some(t) => t
          None => raise @types.ExecError("Table not found: " + table_name)
        }
        let out : Array[Array[@types.Value]] = []
        let ncols = col_indices.length()
        let base_key_col = col_indices[k_slot]
        let full_cols = tbl.columns.length()
        let is_identity = ncols == full_cols &&
          ({
            let mut ok = true
            for k in 0..<ncols {
              if col_indices[k] != k {
                ok = false
              }
            }
            ok
          })
        let (s0, e0) = compute_scan_bounds(tbl, scan_range)
        let mut start_idx = s0
        let mut end_idx = e0
        // If `scan_range` confirms `base_key_col` is clustered ascending, tighten `[start_idx, end_idx)`
        // via O(log N) binary search on `[rf.min_val, rf.max_val]`!
        match scan_range {
          Some(sr) if sr.base_col == base_key_col && rf.domain_tag != 0 => {
            start_idx = lower_bound_rows(
              tbl.rows,
              start_idx,
              end_idx,
              base_key_col,
              rf.min_val,
              true,
            )
            end_idx = upper_bound_rows(
              tbl.rows,
              start_idx,
              end_idx,
              base_key_col,
              rf.max_val,
              true,
            )
            if rf.lead_keys.length() * 3 < end_idx - start_idx {
              let sorted_bkeys = rf.lead_keys.copy()
              sorted_bkeys.sort_by((a, b) => @types.value_order_cmp(a, b, true))
              let mut cur_lo = start_idx
              let mut prev_k : @types.Value? = None
              for bk in sorted_bkeys {
                let is_dup = match prev_k {
                  Some(pk) => @types.sql_eq(pk, bk) == True
                  None => false
                }
                if is_dup {
                  continue
                }
                prev_k = Some(bk)
                if cur_lo >= end_idx {
                  break
                }
                let m_lo = lower_bound_rows(
                  tbl.rows,
                  cur_lo,
                  end_idx,
                  base_key_col,
                  bk,
                  true,
                )
                let mut r_idx = m_lo
                while r_idx < end_idx {
                  let src_row = tbl.rows[r_idx]
                  match @types.sql_compare(src_row[base_key_col], bk) {
                    Some(0) => ()
                    _ => break
                  }
                  stats.rows_scanned += 1
                  stats.logical_rows_scanned += 1
                  let projected : Array[@types.Value] = if is_identity {
                    src_row
                  } else {
                    let p = Array::make(ncols, @types.Value::Null)
                    for k in 0..<ncols {
                      p[k] = src_row[col_indices[k]]
                    }
                    p
                  }
                  let mut pass = true
                  for pred in pushed_preds {
                    if !eval_predicate(
                        pred, projected, outer_env, catalog, stats,
                      ) {
                      pass = false
                      break
                    }
                  }
                  if pass {
                    stats.tuples_evaluated += 1
                    out.push(projected)
                  }
                  r_idx += 1
                }
                cur_lo = r_idx
              }
              return out
            }
          }
          _ => ()
        }
        for r_idx in start_idx..<end_idx {
          let src_row = tbl.rows[r_idx]
          stats.rows_scanned += 1
          stats.logical_rows_scanned += 1
          // Dynamic late-materialization check directly on base cell BEFORE tuple allocation!
          if !rf_may_match(rf, src_row[base_key_col]) {
            continue
          }
          let projected : Array[@types.Value] = if is_identity {
            src_row
          } else {
            let p = Array::make(ncols, @types.Value::Null)
            for k in 0..<ncols {
              p[k] = src_row[col_indices[k]]
            }
            p
          }
          let mut pass = true
          for pred in pushed_preds {
            if !eval_predicate(pred, projected, outer_env, catalog, stats) {
              pass = false
              break
            }
          }
          if pass {
            stats.tuples_evaluated += 1
            out.push(projected)
          }
        }
        return out
      }
    _ => ()
  }
  exec_plan_rows(plan, outer_env, catalog, stats)
}

///|
/// Execute a `PhysicalPlan` and return output rows while recording `ExecStats`.
pub fn exec_plan_rows(
  plan : @plan.PhysicalPlan,
  outer_env : Map[@plan.ColId, @types.Value],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Array[Array[@types.Value]] raise @types.SqlOptError {
  match plan {
    PVectorTier(input~, ..) => exec_plan_rows(input, outer_env, catalog, stats)
    PSingleRow(..) => {
      stats.tuples_evaluated += 1
      [[]]
    }
    PSeqScan(table_name~, col_indices~, pushed_preds~, scan_range~, ..) => {
      let tbl = match catalog.get_table(table_name) {
        Some(t) => t
        None => raise @types.ExecError("Table not found: " + table_name)
      }
      let out : Array[Array[@types.Value]] = []
      let ncols = col_indices.length()
      let full_cols = tbl.columns.length()
      let is_identity = ncols == full_cols &&
        ({
          let mut ok = true
          for k in 0..<ncols {
            if col_indices[k] != k {
              ok = false
            }
          }
          ok
        })
      let (start_idx, end_idx) = compute_scan_bounds(tbl, scan_range)
      for r_idx in start_idx..<end_idx {
        let src_row = tbl.rows[r_idx]
        stats.rows_scanned += 1
        stats.logical_rows_scanned += 1
        let projected : Array[@types.Value] = if is_identity {
          src_row
        } else {
          let p = Array::make(ncols, @types.Value::Null)
          for k in 0..<ncols {
            p[k] = src_row[col_indices[k]]
          }
          p
        }
        let mut pass = true
        for pred in pushed_preds {
          if !eval_predicate(pred, projected, outer_env, catalog, stats) {
            pass = false
            break
          }
        }
        if pass {
          stats.tuples_evaluated += 1
          out.push(projected)
        }
      }
      out
    }
    PFilter(input~, pred~, ..) => {
      let child_rows = exec_plan_rows(input, outer_env, catalog, stats)
      let out : Array[Array[@types.Value]] = []
      for r in child_rows {
        if eval_predicate(pred, r, outer_env, catalog, stats) {
          stats.tuples_evaluated += 1
          out.push(r)
        }
      }
      out
    }
    PProject(input~, exprs~, ..) => {
      let child_rows = exec_plan_rows(input, outer_env, catalog, stats)
      let out : Array[Array[@types.Value]] = []
      let m = exprs.length()
      for r in child_rows {
        let prow = Array::make(m, @types.Value::Null)
        for j in 0..<m {
          prow[j] = eval_pexpr(exprs[j], r, outer_env, catalog, stats)
        }
        stats.tuples_evaluated += 1
        out.push(prow)
      }
      out
    }
    PNestedLoopJoin(left~, right~, kind~, right_arity~, cond~, ..) => {
      let lrows = exec_plan_rows(left, outer_env, catalog, stats)
      let rrows = exec_plan_rows(right, outer_env, catalog, stats)
      let out : Array[Array[@types.Value]] = []
      for lr in lrows {
        let mut matched = false
        for rr in rrows {
          stats.join_comparisons += 1
          stats.logical_join_cmps += 1
          let combined = concat_rows(lr, rr)
          let ok = match cond {
            Some(c) => eval_predicate(c, combined, outer_env, catalog, stats)
            None => true
          }
          if ok {
            matched = true
            match kind {
              Inner | Cross | Left => {
                stats.tuples_evaluated += 1
                out.push(combined)
              }
              Semi => {
                stats.tuples_evaluated += 1
                out.push(lr)
                break
              }
              Anti => break
            }
          }
        }
        if !matched {
          match kind {
            Left => {
              stats.tuples_evaluated += 1
              out.push(pad_right_nulls(lr, right_arity))
            }
            Anti => {
              stats.tuples_evaluated += 1
              out.push(lr)
            }
            _ => ()
          }
        }
      }
      out
    }
    PHashJoin(
      left~,
      right~,
      kind~,
      build_left~,
      runtime_filter~,
      left_keys~,
      right_keys~,
      right_arity~,
      residual~,
      ..
    ) => {
      let out : Array[Array[@types.Value]] = []
      let actual_build_left = if kind == Inner || kind == Semi {
        build_left
      } else {
        false
      }
      if !actual_build_left {
        // Build on `right`, probe with `left` (`Inner`, `Left`, `Semi`, `Anti`)
        let rrows = exec_plan_rows(right, outer_env, catalog, stats)
        let buckets : Map[
          UInt32,
          Array[(Array[@types.Value], Array[@types.Value])],
        ] = Map([])
        let lead_bkeys : Array[@types.Value] = []
        for rr in rrows {
          let rkeys = eval_key_list(right_keys, rr, outer_env, catalog, stats)
          if !join_keys_have_null(rkeys) {
            stats.hash_builds += 1
            stats.logical_hash_builds += 1
            if runtime_filter {
              lead_bkeys.push(rkeys[0])
            }
            let h = hash_tuple_keys(rkeys)
            match buckets.get(h) {
              Some(arr) => arr.push((rkeys, rr))
              None => buckets[h] = [(rkeys, rr)]
            }
          }
        }
        let use_rf = runtime_filter && (kind == Inner || kind == Semi)
        if use_rf && buckets.is_empty() {
          return out
        }
        let lrows = if use_rf {
          exec_probe_with_rf(
            left,
            build_runtime_join_filter(lead_bkeys),
            left_keys[0],
            outer_env,
            catalog,
            stats,
          )
        } else {
          exec_plan_rows(left, outer_env, catalog, stats)
        }
        for lr in lrows {
          let lkeys = eval_key_list(left_keys, lr, outer_env, catalog, stats)
          let mut matched = false
          if !join_keys_have_null(lkeys) {
            let h = hash_tuple_keys(lkeys)
            stats.hash_probes += 1
            stats.logical_hash_probes += 1
            match buckets.get(h) {
              Some(candidates) =>
                for cand in candidates {
                  stats.join_comparisons += 1
                  stats.logical_join_cmps += 1
                  if join_keys_sql_eq(lkeys, cand.0) {
                    let combined = concat_rows(lr, cand.1)
                    let res_ok = match residual {
                      Some(rc) =>
                        eval_predicate(rc, combined, outer_env, catalog, stats)
                      None => true
                    }
                    if res_ok {
                      matched = true
                      match kind {
                        Inner | Cross | Left => {
                          stats.tuples_evaluated += 1
                          out.push(combined)
                        }
                        Semi => {
                          stats.tuples_evaluated += 1
                          out.push(lr)
                          break
                        }
                        Anti => break
                      }
                    }
                  }
                }
              None => ()
            }
          }
          if !matched {
            match kind {
              Left => {
                stats.tuples_evaluated += 1
                out.push(pad_right_nulls(lr, right_arity))
              }
              Anti => {
                stats.tuples_evaluated += 1
                out.push(lr)
              }
              _ => ()
            }
          }
        }
      } else if kind == Semi {
        // CBO Right-Probe SemiJoin: build compact hash index on smaller `left` (`lrows`),
        // push dynamic runtime filter into larger `right`, and emit matched `lrows` once!
        let lrows = exec_plan_rows(left, outer_env, catalog, stats)
        let buckets : Map[UInt32, Array[(Array[@types.Value], Int32)]] = Map([])
        let lead_bkeys : Array[@types.Value] = []
        for idx in 0..<lrows.length() {
          let lr = lrows[idx]
          let lkeys = eval_key_list(left_keys, lr, outer_env, catalog, stats)
          if !join_keys_have_null(lkeys) {
            stats.hash_builds += 1
            stats.logical_hash_builds += 1
            if runtime_filter {
              lead_bkeys.push(lkeys[0])
            }
            let h = hash_tuple_keys(lkeys)
            match buckets.get(h) {
              Some(arr) => arr.push((lkeys, idx))
              None => buckets[h] = [(lkeys, idx)]
            }
          }
        }
        if buckets.is_empty() {
          return out
        }
        let rrows = if runtime_filter {
          exec_probe_with_rf(
            right,
            build_runtime_join_filter(lead_bkeys),
            right_keys[0],
            outer_env,
            catalog,
            stats,
          )
        } else {
          exec_plan_rows(right, outer_env, catalog, stats)
        }
        let matched_flags = Array::make(lrows.length(), false)
        for rr in rrows {
          let rkeys = eval_key_list(right_keys, rr, outer_env, catalog, stats)
          if !join_keys_have_null(rkeys) {
            let h = hash_tuple_keys(rkeys)
            stats.hash_probes += 1
            stats.logical_hash_probes += 1
            match buckets.get(h) {
              Some(candidates) =>
                for cand in candidates {
                  let l_idx = cand.1
                  if !matched_flags[l_idx] {
                    stats.join_comparisons += 1
                    stats.logical_join_cmps += 1
                    if join_keys_sql_eq(cand.0, rkeys) {
                      let res_ok = match residual {
                        Some(rc) =>
                          eval_predicate(
                            rc,
                            concat_rows(lrows[l_idx], rr),
                            outer_env,
                            catalog,
                            stats,
                          )
                        None => true
                      }
                      if res_ok {
                        matched_flags[l_idx] = true
                      }
                    }
                  }
                }
              None => ()
            }
          }
        }
        for idx in 0..<lrows.length() {
          if matched_flags[idx] {
            stats.tuples_evaluated += 1
            out.push(lrows[idx])
          }
        }
      } else {
        // Inner join building on smaller `left` and probing with `right`
        let lrows = exec_plan_rows(left, outer_env, catalog, stats)
        let buckets : Map[
          UInt32,
          Array[(Array[@types.Value], Array[@types.Value])],
        ] = Map([])
        let lead_bkeys : Array[@types.Value] = []
        for lr in lrows {
          let lkeys = eval_key_list(left_keys, lr, outer_env, catalog, stats)
          if !join_keys_have_null(lkeys) {
            stats.hash_builds += 1
            stats.logical_hash_builds += 1
            if runtime_filter {
              lead_bkeys.push(lkeys[0])
            }
            let h = hash_tuple_keys(lkeys)
            match buckets.get(h) {
              Some(arr) => arr.push((lkeys, lr))
              None => buckets[h] = [(lkeys, lr)]
            }
          }
        }
        if runtime_filter && buckets.is_empty() {
          return out
        }
        let rrows = if runtime_filter {
          exec_probe_with_rf(
            right,
            build_runtime_join_filter(lead_bkeys),
            right_keys[0],
            outer_env,
            catalog,
            stats,
          )
        } else {
          exec_plan_rows(right, outer_env, catalog, stats)
        }
        for rr in rrows {
          let rkeys = eval_key_list(right_keys, rr, outer_env, catalog, stats)
          if !join_keys_have_null(rkeys) {
            let h = hash_tuple_keys(rkeys)
            stats.hash_probes += 1
            stats.logical_hash_probes += 1
            match buckets.get(h) {
              Some(candidates) =>
                for cand in candidates {
                  stats.join_comparisons += 1
                  stats.logical_join_cmps += 1
                  if join_keys_sql_eq(cand.0, rkeys) {
                    let combined = concat_rows(cand.1, rr)
                    let res_ok = match residual {
                      Some(rc) =>
                        eval_predicate(rc, combined, outer_env, catalog, stats)
                      None => true
                    }
                    if res_ok {
                      stats.tuples_evaluated += 1
                      out.push(combined)
                    }
                  }
                }
              None => ()
            }
          }
        }
      }
      out
    }
    PMergeJoin(
      left~,
      right~,
      kind~,
      left_keys~,
      right_keys~,
      key_asc~,
      right_arity~,
      residual~,
      ..
    ) =>
      exec_merge_join_core(
        left,
        right,
        kind,
        left_keys,
        right_keys,
        key_asc,
        right_arity,
        residual,
        None,
        outer_env,
        catalog,
        stats,
      )
    PHashAggregate(input~, group_exprs~, aggs~, ..) => {
      let child_rows = exec_plan_rows(input, outer_env, catalog, stats)
      let ngroups = group_exprs.length()
      let naggs = aggs.length()
      if ngroups == 0 {
        // Scalar aggregation (`SELECT COUNT(*), SUM(x) FROM t` without GROUP BY)
        // ALWAYS emits 1 row even when `child_rows` is empty!
        let states : Array[AggState] = []
        for spec in aggs {
          states.push(AggState::new(spec))
        }
        for r in child_rows {
          for a_idx in 0..<naggs {
            let v = match aggs[a_idx].arg {
              Some(ae) => eval_pexpr(ae, r, outer_env, catalog, stats)
              None => Int(1)
            }
            states[a_idx].update(v)
          }
        }
        let out_row = Array::make(naggs, @types.Value::Null)
        for a_idx in 0..<naggs {
          out_row[a_idx] = states[a_idx].finalize()
        }
        stats.tuples_evaluated += 1
        return [out_row]
      }
      // Grouped hash aggregation (`NULL` groups with `NULL` per ANSI SQL!)
      let groups : Array[(Array[@types.Value], Array[AggState])] = []
      let hash_index : Map[UInt32, Array[Int32]] = Map([])
      for r in child_rows {
        let gkey = eval_key_list(group_exprs, r, outer_env, catalog, stats)
        let h = hash_tuple_keys(gkey)
        stats.hash_probes += 1
        stats.logical_hash_probes += 1
        let mut found_idx = -1
        match hash_index.get(h) {
          Some(idxs) =>
            for idx in idxs {
              if group_keys_equiv(groups[idx].0, gkey) {
                found_idx = idx
                break
              }
            }
          None => ()
        }
        if found_idx < 0 {
          stats.hash_builds += 1
          stats.logical_hash_builds += 1
          let states : Array[AggState] = []
          for spec in aggs {
            states.push(AggState::new(spec))
          }
          found_idx = groups.length()
          groups.push((gkey, states))
          match hash_index.get(h) {
            Some(idxs) => idxs.push(found_idx)
            None => hash_index[h] = [found_idx]
          }
        }
        let states = groups[found_idx].1
        for a_idx in 0..<naggs {
          let v = match aggs[a_idx].arg {
            Some(ae) => eval_pexpr(ae, r, outer_env, catalog, stats)
            None => Int(1)
          }
          states[a_idx].update(v)
        }
      }
      let out : Array[Array[@types.Value]] = []
      for grp in groups {
        let row_out = Array::make(ngroups + naggs, @types.Value::Null)
        for g in 0..<ngroups {
          row_out[g] = grp.0[g]
        }
        for a in 0..<naggs {
          row_out[ngroups + a] = grp.1[a].finalize()
        }
        stats.tuples_evaluated += 1
        out.push(row_out)
      }
      out
    }
    PStreamAggregate(input~, group_slots~, aggs~, max_groups~, ..) => {
      let child_rows = match (max_groups, input) {
        (
          Some(mg),
          PMergeJoin(
            left~,
            right~,
            kind~,
            left_keys~,
            right_keys~,
            key_asc~,
            right_arity~,
            residual~,
            ..
          ),
        ) if group_slots.length() == 1 &&
          left_keys.length() == 1 &&
          group_slots[0] == left_keys[0] =>
          exec_merge_join_core(
            left,
            right,
            kind,
            left_keys,
            right_keys,
            key_asc,
            right_arity,
            residual,
            Some(mg),
            outer_env,
            catalog,
            stats,
          )
        _ => exec_plan_rows(input, outer_env, catalog, stats)
      }
      let ngroups = group_slots.length()
      let naggs = aggs.length()
      let out : Array[Array[@types.Value]] = []
      if child_rows.length() == 0 {
        if ngroups == 0 {
          let row_out = Array::make(naggs, @types.Value::Null)
          for a in 0..<naggs {
            row_out[a] = AggState::new(aggs[a]).finalize()
          }
          stats.tuples_evaluated += 1
          out.push(row_out)
        }
        return out
      }
      let extract_key = fn(r : Array[@types.Value]) -> Array[@types.Value] {
        let k = Array::make(ngroups, @types.Value::Null)
        for i in 0..<ngroups {
          k[i] = r[group_slots[i]]
        }
        k
      }
      let mut cur_key = extract_key(child_rows[0])
      let mut cur_states : Array[AggState] = []
      for spec in aggs {
        cur_states.push(AggState::new(spec))
      }
      let flush_group = fn(
        key : Array[@types.Value],
        states : Array[AggState],
      ) -> Unit {
        let row_out = Array::make(ngroups + naggs, @types.Value::Null)
        for g in 0..<ngroups {
          row_out[g] = key[g]
        }
        for a in 0..<naggs {
          row_out[ngroups + a] = states[a].finalize()
        }
        stats.tuples_evaluated += 1
        out.push(row_out)
      }
      for r in child_rows {
        let rk = extract_key(r)
        if ngroups > 0 && !group_keys_equiv(cur_key, rk) {
          flush_group(cur_key, cur_states)
          match max_groups {
            Some(mg) if mg > 0 && out.length() >= mg => return out
            _ => ()
          }
          cur_key = rk
          cur_states = []
          for spec in aggs {
            cur_states.push(AggState::new(spec))
          }
        }
        for a in 0..<naggs {
          let v = match aggs[a].arg {
            Some(ae) => eval_pexpr(ae, r, outer_env, catalog, stats)
            None => Int(1)
          }
          cur_states[a].update(v)
        }
      }
      match max_groups {
        Some(mg) if mg > 0 && out.length() >= mg => return out
        _ => flush_group(cur_key, cur_states)
      }
      out
    }
    PSort(input~, items~, ..) => {
      let child_rows = exec_plan_rows(input, outer_env, catalog, stats)
      let n = child_rows.length()
      let m = items.length()
      let keyed : Array[(Array[@types.Value], Array[@types.Value])] = []
      for i in 0..<n {
        let r = child_rows[i]
        let keys = Array::make(m, @types.Value::Null)
        for k in 0..<m {
          keys[k] = eval_pexpr(items[k].expr, r, outer_env, catalog, stats)
        }
        keyed.push((keys, r))
      }
      keyed.sort_by((a, b) => {
        stats.sort_comparisons += 1
        stats.logical_sort_cmps += 1
        for k in 0..<m {
          if !@types.exact_key_equiv(a.0[k], b.0[k]) {
            let c = @types.value_order_cmp(a.0[k], b.0[k], items[k].asc)
            if c != 0 {
              return c
            }
          }
        }
        0
      })
      let out : Array[Array[@types.Value]] = []
      for item in keyed {
        out.push(item.1)
      }
      out
    }
    PDistinct(input~, ..) => {
      let child_rows = exec_plan_rows(input, outer_env, catalog, stats)
      let out : Array[Array[@types.Value]] = []
      let seen : Map[UInt32, Array[Array[@types.Value]]] = Map([])
      for r in child_rows {
        let h = hash_tuple_keys(r)
        stats.hash_probes += 1
        stats.logical_hash_probes += 1
        let mut dup = false
        match seen.get(h) {
          Some(bucket) =>
            for prev in bucket {
              if group_keys_equiv(prev, r) {
                dup = true
                break
              }
            }
          None => ()
        }
        if !dup {
          stats.hash_builds += 1
          stats.logical_hash_builds += 1
          match seen.get(h) {
            Some(bucket) => bucket.push(r)
            None => seen[h] = [r]
          }
          stats.tuples_evaluated += 1
          out.push(r)
        }
      }
      out
    }
    PLimit(input~, limit~, offset~, ..) => {
      let child_rows = exec_plan_rows(input, outer_env, catalog, stats)
      let out : Array[Array[@types.Value]] = []
      let ng = child_rows.length()
      let start = if offset < 0 { 0 } else if offset > ng { ng } else { offset }
      let out_len = match limit {
        Some(lim) => @verified.topk_slice_bounds_safe(ng, offset, lim)
        None => ng - start
      }
      for i in start..<(start + out_len) {
        out.push(child_rows[i])
      }
      out
    }
    PWindow(input~, specs~, ..) => {
      let child_rows = exec_plan_rows(input, outer_env, catalog, stats)
      let n = child_rows.length()
      if n == 0 {
        return []
      }
      let m = specs.length()
      let results : Array[Array[@types.Value]] = Array::make(m, [])
      for s_idx in 0..<m {
        let spec = specs[s_idx]
        let res : Array[@types.Value] = Array::make(n, @types.Value::Null)
        let partitions : Array[Array[Int32]] = []
        let part_keys : Array[Array[@types.Value]] = []
        if spec.partition_by.length() == 0 {
          let all : Array[Int32] = Array::make(n, 0)
          for i in 0..<n {
            all[i] = i
          }
          partitions.push(all)
          part_keys.push([])
        } else {
          let hash_index : Map[UInt32, Array[Int32]] = Map([])
          for i in 0..<n {
            let key = eval_key_list(
              spec.partition_by,
              child_rows[i],
              outer_env,
              catalog,
              stats,
            )
            let h = hash_tuple_keys(key)
            let mut found = -1
            match hash_index.get(h) {
              Some(idxs) =>
                for idx in idxs {
                  if group_keys_equiv(part_keys[idx], key) {
                    found = idx
                    break
                  }
                }
              None => ()
            }
            if found < 0 {
              found = partitions.length()
              partitions.push([])
              part_keys.push(key)
              match hash_index.get(h) {
                Some(idxs) => idxs.push(found)
                None => hash_index[h] = [found]
              }
            }
            partitions[found].push(i)
          }
        }
        let order_exprs : Array[@plan.PExpr] = []
        for it in spec.order_by {
          order_exprs.push(it.expr)
        }
        for p_idx in 0..<partitions.length() {
          let part = partitions[p_idx]
          let plen = part.length()
          if spec.order_by.length() > 0 {
            let keys : Array[Array[@types.Value]] = Array::make(plen, [])
            for pos in 0..<plen {
              keys[pos] = eval_key_list(
                order_exprs,
                child_rows[part[pos]],
                outer_env,
                catalog,
                stats,
              )
            }
            let order : Array[Int32] = Array::make(plen, 0)
            for i in 0..<plen {
              order[i] = i
            }
            order.sort_by((a, b) => {
              stats.sort_comparisons += 1
              stats.logical_sort_cmps += 1
              for k in 0..<spec.order_by.length() {
                if !@types.exact_key_equiv(keys[a][k], keys[b][k]) {
                  let c = @types.value_order_cmp(
                    keys[a][k],
                    keys[b][k],
                    spec.order_by[k].asc,
                  )
                  if c != 0 {
                    return c
                  }
                }
              }
              let ra = part[a]
              let rb = part[b]
              if ra < rb {
                -1
              } else if ra > rb {
                1
              } else {
                0
              }
            })
            match spec.func {
              RowNumber =>
                for pos in 0..<plen {
                  res[part[order[pos]]] = Int(pos + 1)
                }
              Rank => {
                let mut rank = 1
                for pos in 0..<plen {
                  if pos > 0 &&
                    !group_keys_equiv(keys[order[pos]], keys[order[pos - 1]]) {
                    rank = pos + 1
                  }
                  res[part[order[pos]]] = Int(rank)
                }
              }
              Sum | Avg | Count | CountStar => {
                let state = AggState::new({
                  func: window_func_to_agg(spec.func),
                  distinct: false,
                  arg: spec.arg,
                })
                let mut pos = 0
                while pos < plen {
                  let group_start = pos
                  let group_key = keys[order[pos]]
                  while pos < plen &&
                        group_keys_equiv(keys[order[pos]], group_key) {
                    let row_idx = part[order[pos]]
                    let v = match spec.arg {
                      Some(ae) =>
                        eval_pexpr(
                          ae,
                          child_rows[row_idx],
                          outer_env,
                          catalog,
                          stats,
                        )
                      None => Int(1)
                    }
                    state.update(v)
                    pos += 1
                  }
                  let snapshot = state.finalize()
                  for q in group_start..<pos {
                    res[part[order[q]]] = snapshot
                  }
                }
              }
            }
          } else {
            match spec.func {
              RowNumber =>
                for pos in 0..<plen {
                  res[part[pos]] = Int(pos + 1)
                }
              Rank =>
                for pos in 0..<plen {
                  res[part[pos]] = Int(1)
                }
              Sum | Avg | Count | CountStar => {
                let state = AggState::new({
                  func: window_func_to_agg(spec.func),
                  distinct: false,
                  arg: spec.arg,
                })
                for pos in 0..<plen {
                  let row_idx = part[pos]
                  let v = match spec.arg {
                    Some(ae) =>
                      eval_pexpr(
                        ae,
                        child_rows[row_idx],
                        outer_env,
                        catalog,
                        stats,
                      )
                    None => Int(1)
                  }
                  state.update(v)
                }
                let snapshot = state.finalize()
                for pos in 0..<plen {
                  res[part[pos]] = snapshot
                }
              }
            }
          }
        }
        results[s_idx] = res
      }
      let out : Array[Array[@types.Value]] = Array::make(n, [])
      for i in 0..<n {
        let src = child_rows[i]
        let row = Array::make(src.length() + m, @types.Value::Null)
        for j in 0..<src.length() {
          row[j] = src[j]
        }
        for s_idx in 0..<m {
          row[src.length() + s_idx] = results[s_idx][i]
        }
        out[i] = row
      }
      stats.tuples_evaluated += n
      out
    }
  }
}

///|
fn set_op_seen_contains(
  seen : Map[UInt32, Array[Array[@types.Value]]],
  row : Array[@types.Value],
  stats : @types.ExecStats,
) -> Bool {
  let h = hash_tuple_keys(row)
  stats.hash_probes += 1
  stats.logical_hash_probes += 1
  match seen.get(h) {
    Some(bucket) => {
      for prev in bucket {
        if group_keys_equiv(prev, row) {
          return true
        }
      }
      false
    }
    None => false
  }
}

///|
fn set_op_insert_if_new(
  seen : Map[UInt32, Array[Array[@types.Value]]],
  row : Array[@types.Value],
  stats : @types.ExecStats,
) -> Bool {
  let h = hash_tuple_keys(row)
  stats.hash_probes += 1
  stats.logical_hash_probes += 1
  match seen.get(h) {
    Some(bucket) => {
      for prev in bucket {
        if group_keys_equiv(prev, row) {
          return false
        }
      }
      stats.hash_builds += 1
      stats.logical_hash_builds += 1
      bucket.push(row)
      true
    }
    None => {
      stats.hash_builds += 1
      stats.logical_hash_builds += 1
      seen[h] = [row]
      true
    }
  }
}

///|
/// Combine two materialized branch results under SQL set-operation semantics.
/// `NULL` equals `NULL` and cross-type numeric keys compare equal (matching SQLite).
pub fn combine_set_op_rows(
  left : Array[Array[@types.Value]],
  right : Array[Array[@types.Value]],
  op : @sql.SetOpKind,
  stats : @types.ExecStats,
) -> Array[Array[@types.Value]] {
  match op {
    UnionAll => {
      let out : Array[Array[@types.Value]] = []
      for r in left {
        out.push(r)
      }
      for r in right {
        out.push(r)
      }
      out
    }
    Union => {
      let out : Array[Array[@types.Value]] = []
      let seen : Map[UInt32, Array[Array[@types.Value]]] = Map([])
      for r in left {
        if set_op_insert_if_new(seen, r, stats) {
          out.push(r)
        }
      }
      for r in right {
        if set_op_insert_if_new(seen, r, stats) {
          out.push(r)
        }
      }
      out
    }
    Intersect => {
      let right_set : Map[UInt32, Array[Array[@types.Value]]] = Map([])
      for r in right {
        let _ = set_op_insert_if_new(right_set, r, stats)
      }
      let emitted : Map[UInt32, Array[Array[@types.Value]]] = Map([])
      let out : Array[Array[@types.Value]] = []
      for r in left {
        if set_op_seen_contains(right_set, r, stats) &&
          set_op_insert_if_new(emitted, r, stats) {
          out.push(r)
        }
      }
      out
    }
    Except => {
      let right_set : Map[UInt32, Array[Array[@types.Value]]] = Map([])
      for r in right {
        let _ = set_op_insert_if_new(right_set, r, stats)
      }
      let emitted : Map[UInt32, Array[Array[@types.Value]]] = Map([])
      let out : Array[Array[@types.Value]] = []
      for r in left {
        if !set_op_seen_contains(right_set, r, stats) &&
          set_op_insert_if_new(emitted, r, stats) {
          out.push(r)
        }
      }
      out
    }
  }
}

///|
/// Apply compound-query `ORDER BY` / `LIMIT` / `OFFSET` over materialized rows.
pub fn sort_limit_set_op_rows(
  rows : Array[Array[@types.Value]],
  order_by : Array[@plan.SetOpOrderItem],
  limit : Int32?,
  offset : Int32,
  stats : @types.ExecStats,
) -> Array[Array[@types.Value]] {
  let sorted = rows.copy()
  if order_by.length() > 0 {
    sorted.sort_by((a, b) => {
      stats.sort_comparisons += 1
      stats.logical_sort_cmps += 1
      for item in order_by {
        let av = a[item.col_idx]
        let bv = b[item.col_idx]
        if !@types.exact_key_equiv(av, bv) {
          let c = @types.value_order_cmp(av, bv, item.asc)
          if c != 0 {
            return c
          }
        }
      }
      0
    })
  }
  let out : Array[Array[@types.Value]] = []
  let start = if offset < sorted.length() { offset } else { sorted.length() }
  let end = match limit {
    Some(lim) =>
      if lim <= 0 {
        start
      } else {
        let remaining = sorted.length() - start
        if lim >= remaining {
          sorted.length()
        } else {
          start + lim
        }
      }
    None => sorted.length()
  }
  for i in start..<end {
    out.push(sorted[i])
  }
  out
}

///|
/// Execute a top-level `PhysicalPlan` and wrap into `QueryResult`.
pub fn execute_physical(
  plan : @plan.PhysicalPlan,
  out_names : Array[String],
  catalog : @types.Catalog,
) -> @types.QueryResult raise @types.SqlOptError {
  match plan {
    PVectorTier(tier=6, input~, ..) =>
      return execute_latemat_physical(input, out_names, catalog)
    PVectorTier(tier=8, input~, prog~, ..) =>
      return execute_holistic_physical_o8(input, prog, out_names, catalog)
    PVectorTier(input~, prog~, ..) =>
      return execute_holistic_physical(input, prog, out_names, catalog)
    _ => ()
  }
  if plan_uses_columnar(plan) {
    return execute_columnar_physical(plan, out_names, catalog)
  }
  let stats = @types.ExecStats::new()
  let empty_env : Map[@plan.ColId, @types.Value] = Map([])
  let rows = exec_plan_rows(plan, empty_env, catalog, stats)
  stats.output_rows = rows.length()
  { columns: out_names, rows, stats, }
}

///|
fn exec_merge_join_core(
  left : @plan.PhysicalPlan,
  right : @plan.PhysicalPlan,
  kind : @sql.JoinKind,
  left_keys : Array[Int32],
  right_keys : Array[Int32],
  key_asc : Array[Bool],
  right_arity : Int32,
  residual : @plan.PExpr?,
  max_emitted_groups : Int32?,
  outer_env : Map[@plan.ColId, @types.Value],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Array[Array[@types.Value]] raise @types.SqlOptError {
  let out : Array[Array[@types.Value]] = []
  // Fast Clustered Right-Lookup Merge Path (`O4_Cascades`+):
  // When `right` is a verified clustered-ascending `PSeqScan` on `right_keys[0]`,
  // stream/gallop directly into `rtbl.rows` at surviving `left` keys with early stop on Semi/Anti & Top-K!
  if left_keys.length() == 1 && key_asc[0] {
    match right {
      PSeqScan(
        table_name=rt_name,
        col_indices=r_cols,
        pushed_preds=r_preds,
        scan_range=Some(rsr),
        ..
      ) if right_keys[0] >= 0 &&
        right_keys[0] < r_cols.length() &&
        rsr.base_col == r_cols[right_keys[0]] => {
        let rtbl = match catalog.get_table(rt_name) {
          Some(t) => t
          None => raise @types.ExecError("Table not found: " + rt_name)
        }
        let r_ncols = r_cols.length()
        let r_base_key = rsr.base_col
        let r_full = rtbl.columns.length()
        let r_ident = r_ncols == r_full &&
          ({
            let mut ok = true
            for k in 0..<r_ncols {
              if r_cols[k] != k {
                ok = false
              }
            }
            ok
          })
        let (r_start, r_end) = compute_scan_bounds(rtbl, Some(rsr))
        let lk0_slot = left_keys[0]
        let mut cur_r_lo = r_start
        let mut cached_lk : @types.Value? = None
        let mut cached_rgroup : Array[Array[@types.Value]] = []
        let mut emitted_groups = 0
        let mut last_emitted_lk : @types.Value? = None

        let process_left_row = fn(
          lr : Array[@types.Value],
        ) -> Bool raise @types.SqlOptError {
          let lkv = lr[lk0_slot]
          if lkv is Null {
            if kind == Left || kind == Anti {
              match max_emitted_groups {
                Some(mg) => {
                  let is_new_grp = match last_emitted_lk {
                    Some(Null) => false
                    _ => true
                  }
                  if is_new_grp {
                    if mg > 0 && emitted_groups >= mg {
                      return false
                    }
                    emitted_groups += 1
                    last_emitted_lk = Some(Null)
                  }
                }
                None => ()
              }
              stats.tuples_evaluated += 1
              out.push(
                if kind == Left {
                  pad_right_nulls(lr, right_arity)
                } else {
                  lr
                },
              )
            }
            return true
          }
          let reuse = match cached_lk {
            Some(ck) => @types.sql_eq(ck, lkv) == True
            None => false
          }
          if !reuse {
            cached_rgroup = []
            if cur_r_lo < r_end {
              let m_lo = lower_bound_rows(
                rtbl.rows,
                cur_r_lo,
                r_end,
                r_base_key,
                lkv,
                true,
              )
              stats.join_comparisons += 1
              stats.logical_join_cmps += 1
              let mut r_idx = m_lo
              while r_idx < r_end {
                let src_rr = rtbl.rows[r_idx]
                match @types.sql_compare(src_rr[r_base_key], lkv) {
                  Some(0) => ()
                  _ => break
                }
                stats.rows_scanned += 1
                stats.logical_rows_scanned += 1
                let pr : Array[@types.Value] = if r_ident {
                  src_rr
                } else {
                  let p = Array::make(r_ncols, @types.Value::Null)
                  for k in 0..<r_ncols {
                    p[k] = src_rr[r_cols[k]]
                  }
                  p
                }
                let mut r_pass = true
                for rpred in r_preds {
                  if !eval_predicate(rpred, pr, outer_env, catalog, stats) {
                    r_pass = false
                    break
                  }
                }
                r_idx += 1
                if r_pass {
                  stats.tuples_evaluated += 1
                  cached_rgroup.push(pr)
                  if (kind == Semi || kind == Anti) && residual is None {
                    break
                  }
                }
              }
              cur_r_lo = r_idx
            }
            cached_lk = Some(lkv)
          }
          let mut matched = false
          for rr in cached_rgroup {
            let combined = concat_rows(lr, rr)
            let res_ok = match residual {
              Some(rc) =>
                eval_predicate(rc, combined, outer_env, catalog, stats)
              None => true
            }
            if res_ok {
              if !matched {
                match max_emitted_groups {
                  Some(mg) if kind != Anti => {
                    let same_em = match last_emitted_lk {
                      Some(lek) => @types.sql_eq(lek, lkv) == True
                      None => false
                    }
                    if !same_em {
                      if mg > 0 && emitted_groups >= mg {
                        return false
                      }
                      emitted_groups += 1
                      last_emitted_lk = Some(lkv)
                    }
                  }
                  _ => ()
                }
              }
              matched = true
              match kind {
                Inner | Cross | Left => {
                  stats.tuples_evaluated += 1
                  out.push(combined)
                }
                Semi => {
                  stats.tuples_evaluated += 1
                  out.push(lr)
                  break
                }
                Anti => break
              }
            }
          }
          if !matched && (kind == Left || kind == Anti) {
            match max_emitted_groups {
              Some(mg) => {
                let same_em = match last_emitted_lk {
                  Some(lek) => @types.sql_eq(lek, lkv) == True
                  None => false
                }
                if !same_em {
                  if mg > 0 && emitted_groups >= mg {
                    return false
                  }
                  emitted_groups += 1
                  last_emitted_lk = Some(lkv)
                }
              }
              None => ()
            }
            stats.tuples_evaluated += 1
            out.push(
              if kind == Left {
                pad_right_nulls(lr, right_arity)
              } else {
                lr
              },
            )
          }
          true
        }

        // Stream `left` row-by-row if `left` is a `PSeqScan` under `max_emitted_groups`!
        match (max_emitted_groups, left) {
          (
            Some(_),
            PSeqScan(
              table_name=lt_name,
              col_indices=l_cols,
              pushed_preds=l_preds,
              scan_range=lsr,
              ..
            ),
          ) => {
            let ltbl = match catalog.get_table(lt_name) {
              Some(t) => t
              None => raise @types.ExecError("Table not found: " + lt_name)
            }
            let l_ncols = l_cols.length()
            let l_full = ltbl.columns.length()
            let l_ident = l_ncols == l_full &&
              ({
                let mut ok = true
                for k in 0..<l_ncols {
                  if l_cols[k] != k {
                    ok = false
                  }
                }
                ok
              })
            let (l_start, l_end) = compute_scan_bounds(ltbl, lsr)
            for l_idx in l_start..<l_end {
              let src_lr = ltbl.rows[l_idx]
              stats.rows_scanned += 1
              stats.logical_rows_scanned += 1
              let pl : Array[@types.Value] = if l_ident {
                src_lr
              } else {
                let p = Array::make(l_ncols, @types.Value::Null)
                for k in 0..<l_ncols {
                  p[k] = src_lr[l_cols[k]]
                }
                p
              }
              let mut l_pass = true
              for lpred in l_preds {
                if !eval_predicate(lpred, pl, outer_env, catalog, stats) {
                  l_pass = false
                  break
                }
              }
              if l_pass {
                stats.tuples_evaluated += 1
                if !process_left_row(pl) {
                  break
                }
              }
            }
            return out
          }
          _ => ()
        }

        let lrows = exec_plan_rows(left, outer_env, catalog, stats)
        for lr in lrows {
          if !process_left_row(lr) {
            break
          }
        }
        return out
      }
      _ => ()
    }
  }

  // General Multi-Key / DESC / Non-Base-Scan MergeJoin
  let lrows = exec_plan_rows(left, outer_env, catalog, stats)
  if lrows.is_empty() {
    return out
  }
  let rrows_raw = exec_plan_rows(right, outer_env, catalog, stats)
  let has_null_slot = fn(
    r : Array[@types.Value],
    slots : Array[Int32],
  ) -> Bool {
    for s in slots {
      if r[s] is Null {
        return true
      }
    }
    false
  }
  let rrows : Array[Array[@types.Value]] = []
  for rr in rrows_raw {
    if !has_null_slot(rr, right_keys) {
      rrows.push(rr)
    }
  }
  let nl = lrows.length()
  let nr = rrows.length()
  let nkeys = left_keys.length()
  let cmp_lr = fn(lr : Array[@types.Value], rr : Array[@types.Value]) -> Int32 {
    for k in 0..<nkeys {
      let lv = lr[left_keys[k]]
      let rv = rr[right_keys[k]]
      if @types.sql_eq(lv, rv) != True {
        return @types.value_order_cmp(lv, rv, key_asc[k])
      }
    }
    0
  }
  let mut i = 0
  let mut j = 0
  while i < nl {
    let lr = lrows[i]
    if has_null_slot(lr, left_keys) {
      if kind == Left {
        stats.tuples_evaluated += 1
        out.push(pad_right_nulls(lr, right_arity))
      } else if kind == Anti {
        stats.tuples_evaluated += 1
        out.push(lr)
      }
      i += 1
      continue
    }
    while j < nr && cmp_lr(lr, rrows[j]) > 0 {
      stats.join_comparisons += 1
      stats.logical_join_cmps += 1
      j += 1
    }
    let mut matched = false
    let mut jr = j
    while jr < nr {
      stats.join_comparisons += 1
      stats.logical_join_cmps += 1
      let c = cmp_lr(lr, rrows[jr])
      if c != 0 {
        break
      }
      let combined = concat_rows(lr, rrows[jr])
      let res_ok = match residual {
        Some(rc) => eval_predicate(rc, combined, outer_env, catalog, stats)
        None => true
      }
      if res_ok {
        matched = true
        match kind {
          Inner | Cross | Left => {
            stats.tuples_evaluated += 1
            out.push(combined)
          }
          Semi => {
            stats.tuples_evaluated += 1
            out.push(lr)
            break
          }
          Anti => break
        }
      }
      jr += 1
    }
    if !matched {
      match kind {
        Left => {
          stats.tuples_evaluated += 1
          out.push(pad_right_nulls(lr, right_arity))
        }
        Anti => {
          stats.tuples_evaluated += 1
          out.push(lr)
        }
        _ => ()
      }
    }
    i += 1
  }
  out
}
