///|
/// Table and column statistics catalog (`ANALYZE`) and baseline cost formulas.

///|
#derive(@debug.Debug)
pub(all) struct ColumnStats {
  mut ndv : Int32
  mut null_count : Int32
  mut is_sorted_asc : Bool
  mut min_val : @types.Value?
  mut max_val : @types.Value?
  /// Top-K Most-Common-Values `(value, exact_count)` sorted by count descending.
  mut mcv : Array[(@types.Value, Int32)]
  /// Equi-depth histogram quantile boundaries (sorted ascending).
  mut histogram : Array[@types.Value]
}

///|
pub fn ColumnStats::empty() -> ColumnStats {
  {
    ndv: 0,
    null_count: 0,
    is_sorted_asc: false,
    min_val: None,
    max_val: None,
    mcv: [],
    histogram: [],
  }
}

///|
#derive(@debug.Debug)
pub(all) struct TableStats {
  table_name : String
  mut row_count : Int32
  columns : Map[String, ColumnStats]
  col_by_idx : FixedArray[ColumnStats?]
}

///|
#derive(@debug.Debug)
pub(all) struct StatsCatalog {
  tables : Map[String, TableStats]
}

///|
pub fn StatsCatalog::new() -> StatsCatalog {
  { tables: Map([]), }
}

///|
pub fn StatsCatalog::table_row_count(
  self : StatsCatalog,
  catalog : @types.Catalog,
  table_name : String,
) -> Double {
  match self.tables.get(table_name) {
    Some(ts) => ts.row_count.to_double()
    None => {
      let key = table_name.to_lower()
      match self.tables.get(key) {
        Some(ts) => ts.row_count.to_double()
        None =>
          match catalog.tables.get(key) {
            Some(tbl) => tbl.row_count().to_double()
            None => 100.0
          }
      }
    }
  }
}

///|
pub fn StatsCatalog::get_col_stats(
  self : StatsCatalog,
  table_name : String,
  col_name : String,
) -> ColumnStats? {
  let ts_opt = match self.tables.get(table_name) {
    Some(ts) => Some(ts)
    None => self.tables.get(table_name.to_lower())
  }
  match ts_opt {
    Some(ts) =>
      match ts.columns.get(col_name) {
        Some(cs) => Some(cs)
        None => ts.columns.get(col_name.to_lower())
      }
    None => None
  }
}

///|
fn hist_quantile_idx(k : Int32, b : Int32, n : Int32) -> Int32 {
  if k == b {
    n - 1
  } else {
    (k.to_int64() * n.to_int64() / b.to_int64()).to_int()
  }
}

///|
fn masked_valid_word(
  valid : FixedArray[UInt64],
  w : Int32,
  nrows : Int32,
) -> UInt64 {
  let raw = valid[w]
  let rem = nrows - (w << 6)
  if rem <= 0 {
    0UL
  } else if rem < 64 {
    raw & ((1UL << rem) - 1UL)
  } else {
    raw
  }
}

///|
fn count_valid_rows(valid : FixedArray[UInt64], nrows : Int32) -> Int32 {
  let mut total = 0
  for w in 0..<valid.length() {
    total += masked_valid_word(valid, w, nrows).popcnt()
  }
  total
}

///|
/// Online bounded Top-K insertion preserving exact `(count DESC, value ASC)` tie order
/// when keys are fed in strictly ascending order.
fn push_top_int(
  keys : FixedArray[Int32],
  cnts : FixedArray[Int32],
  len : Int32,
  k_cap : Int32,
  key : Int32,
  cnt : Int32,
) -> Int32 {
  if k_cap <= 0 {
    return 0
  }
  if len == k_cap && cnt <= cnts[k_cap - 1] {
    return len
  }
  let new_len = if len < k_cap { len + 1 } else { k_cap }
  let mut pos = if len < k_cap { len } else { k_cap - 1 }
  while pos > 0 && cnt > cnts[pos - 1] {
    keys[pos] = keys[pos - 1]
    cnts[pos] = cnts[pos - 1]
    pos -= 1
  }
  keys[pos] = key
  cnts[pos] = cnt
  new_len
}

///|
fn push_top_float(
  vals : FixedArray[Double],
  cnts : FixedArray[Int32],
  len : Int32,
  k_cap : Int32,
  val : Double,
  cnt : Int32,
) -> Int32 {
  if k_cap <= 0 {
    return 0
  }
  if len == k_cap && cnt <= cnts[k_cap - 1] {
    return len
  }
  let new_len = if len < k_cap { len + 1 } else { k_cap }
  let mut pos = if len < k_cap { len } else { k_cap - 1 }
  while pos > 0 && cnt > cnts[pos - 1] {
    vals[pos] = vals[pos - 1]
    cnts[pos] = cnts[pos - 1]
    pos -= 1
  }
  vals[pos] = val
  cnts[pos] = cnt
  new_len
}

///|
fn float_asc_cmp(a : Double, b : Double) -> Int32 {
  if a.is_nan() {
    if b.is_nan() {
      0
    } else {
      1
    }
  } else if b.is_nan() {
    -1
  } else if a < b {
    -1
  } else if a > b {
    1
  } else {
    0
  }
}

///|
fn float_equiv(a : Double, b : Double) -> Bool {
  if a.is_nan() && b.is_nan() {
    true
  } else if a.is_nan() || b.is_nan() {
    false
  } else {
    (a - b).abs() <= 1.0e-9
  }
}

///|
fn all_null_col_stats(nrows : Int32) -> ColumnStats {
  {
    ndv: 0,
    null_count: nrows,
    is_sorted_asc: false,
    min_val: None,
    max_val: None,
    mcv: [],
    histogram: [],
  }
}

///|
/// $O(N + \text{dlen})$ zero-sorting statistics over dictionary-sorted `StrCol`
/// ($O(1)$ when `dlen == nrows && !has_nulls`).
fn analyze_str_col(
  nrows : Int32,
  sorted_asc : Bool,
  dict_ids : FixedArray[Int32],
  dict_vals : Array[String],
  has_nulls : Bool,
  k_cap : Int32,
  b_cap : Int32,
) -> ColumnStats {
  let dlen = dict_vals.length()
  if nrows == 0 || dlen == 0 {
    return all_null_col_stats(nrows)
  }
  // O(1) fast path for unique non-null string columns (e.g. `c_name`, `p_name`, `s_name`)
  if !has_nulls && dlen == nrows {
    let mcv : Array[(@types.Value, Int32)] = []
    if dlen <= k_cap {
      for j in 0..<dlen {
        mcv.push((Str(dict_vals[j]), 1))
      }
    }
    let b = if nrows < b_cap { nrows } else { b_cap }
    let histogram : Array[@types.Value] = Array::make(b + 1, Null)
    for k in 0..<=b {
      histogram[k] = Str(dict_vals[hist_quantile_idx(k, b, nrows)])
    }
    return {
      ndv: dlen,
      null_count: 0,
      is_sorted_asc: sorted_asc,
      min_val: Some(Str(dict_vals[0])),
      max_val: Some(Str(dict_vals[dlen - 1])),
      mcv,
      histogram,
    }
  }
  let counts = FixedArray::make(dlen, 0)
  let mut n = 0
  if !has_nulls {
    for r in 0..<nrows {
      counts[dict_ids[r]] += 1
    }
    n = nrows
  } else {
    for r in 0..<nrows {
      let id = dict_ids[r]
      if id >= 0 {
        counts[id] += 1
        n += 1
      }
    }
  }
  if n == 0 {
    return all_null_col_stats(nrows)
  }
  let top_ids = FixedArray::make(k_cap, 0)
  let top_cnts = FixedArray::make(k_cap, 0)
  let mut top_len = 0
  let mut ndv = 0
  let mut min_id = -1
  let mut max_id = -1
  for id in 0..<dlen {
    let c = counts[id]
    if c > 0 {
      if min_id < 0 {
        min_id = id
      }
      max_id = id
      ndv += 1
      top_len = push_top_int(top_ids, top_cnts, top_len, k_cap, id, c)
    }
  }
  let mcv : Array[(@types.Value, Int32)] = []
  for j in 0..<top_len {
    if top_cnts[j] > 1 || ndv <= k_cap {
      mcv.push((Str(dict_vals[top_ids[j]]), top_cnts[j]))
    }
  }
  let b = if n < b_cap { n } else { b_cap }
  let histogram : Array[@types.Value] = Array::make(b + 1, Null)
  let mut cur_id = min_id
  let mut cum_end = counts[cur_id]
  for k in 0..<=b {
    let target = hist_quantile_idx(k, b, n)
    while cum_end <= target {
      cur_id += 1
      cum_end += counts[cur_id]
    }
    histogram[k] = Str(dict_vals[cur_id])
  }
  {
    ndv,
    null_count: nrows - n,
    is_sorted_asc: sorted_asc,
    min_val: Some(Str(dict_vals[min_id])),
    max_val: Some(Str(dict_vals[max_id])),
    mcv,
    histogram,
  }
}

///|
/// Unboxed statistics over `IntCol` exploiting `DenseIdentityPK` ($O(1)$),
/// `MultiCSR` ($O(\text{span})$), `UniqueDirect`, `IntZoneMap` counting sort, and unboxed `Int32` sort fallback.
fn analyze_int_col(
  nrows : Int32,
  sorted_asc : Bool,
  col_index : @types.ColIndex,
  synopsis : @types.ColSynopsis,
  data : FixedArray[Int32],
  valid : FixedArray[UInt64],
  has_nulls : Bool,
  k_cap : Int32,
  b_cap : Int32,
) -> ColumnStats {
  if nrows == 0 {
    return ColumnStats::empty()
  }
  if !has_nulls {
    match col_index {
      DenseIdentityPK(min_key~, max_key~) => {
        let mcv : Array[(@types.Value, Int32)] = []
        if nrows <= k_cap {
          for j in 0..<nrows {
            mcv.push((Int(min_key + j), 1))
          }
        }
        let b = if nrows < b_cap { nrows } else { b_cap }
        let histogram : Array[@types.Value] = Array::make(b + 1, Null)
        for k in 0..<=b {
          histogram[k] = Int(min_key + hist_quantile_idx(k, b, nrows))
        }
        return {
          ndv: nrows,
          null_count: 0,
          is_sorted_asc: sorted_asc,
          min_val: Some(Int(min_key)),
          max_val: Some(Int(max_key)),
          mcv,
          histogram,
        }
      }
      MultiCSR(min_key~, max_key~, offsets~) => {
        let span = (max_key.to_int64() - min_key.to_int64()).to_int()
        let top_keys = FixedArray::make(k_cap, 0)
        let top_cnts = FixedArray::make(k_cap, 0)
        let mut top_len = 0
        let mut ndv = 0
        for d in 0..<=span {
          let c = offsets[d + 1] - offsets[d]
          if c > 0 {
            ndv += 1
            top_len = push_top_int(
              top_keys,
              top_cnts,
              top_len,
              k_cap,
              min_key + d,
              c,
            )
          }
        }
        let mcv : Array[(@types.Value, Int32)] = []
        for j in 0..<top_len {
          if top_cnts[j] > 1 || ndv <= k_cap {
            mcv.push((Int(top_keys[j]), top_cnts[j]))
          }
        }
        let b = if nrows < b_cap { nrows } else { b_cap }
        let histogram : Array[@types.Value] = Array::make(b + 1, Null)
        for k in 0..<=b {
          histogram[k] = Int(data[hist_quantile_idx(k, b, nrows)])
        }
        return {
          ndv,
          null_count: 0,
          is_sorted_asc: sorted_asc,
          min_val: Some(Int(min_key)),
          max_val: Some(Int(max_key)),
          mcv,
          histogram,
        }
      }
      UniqueDirect(min_key~, max_key~, row_of_key~) => {
        let mcv : Array[(@types.Value, Int32)] = []
        if nrows <= k_cap {
          for d in 0..<row_of_key.length() {
            if row_of_key[d] >= 0 {
              mcv.push((Int(min_key + d), 1))
            }
          }
        }
        let b = if nrows < b_cap { nrows } else { b_cap }
        let histogram : Array[@types.Value] = Array::make(b + 1, Null)
        if sorted_asc {
          for k in 0..<=b {
            histogram[k] = Int(data[hist_quantile_idx(k, b, nrows)])
          }
        } else {
          let mut cur_d = 0
          let mut cum_end = if row_of_key[0] >= 0 { 1 } else { 0 }
          for k in 0..<=b {
            let target = hist_quantile_idx(k, b, nrows)
            while cum_end <= target {
              cur_d += 1
              if row_of_key[cur_d] >= 0 {
                cum_end += 1
              }
            }
            histogram[k] = Int(min_key + cur_d)
          }
        }
        return {
          ndv: nrows,
          null_count: 0,
          is_sorted_asc: sorted_asc,
          min_val: Some(Int(min_key)),
          max_val: Some(Int(max_key)),
          mcv,
          histogram,
        }
      }
      NoIndex => ()
    }
    if sorted_asc {
      let top_keys = FixedArray::make(k_cap, 0)
      let top_cnts = FixedArray::make(k_cap, 0)
      let mut top_len = 0
      let mut ndv = 0
      let mut i = 0
      while i < nrows {
        let v = data[i]
        let mut cnt = 1
        while i + cnt < nrows && data[i + cnt] == v {
          cnt += 1
        }
        ndv += 1
        top_len = push_top_int(top_keys, top_cnts, top_len, k_cap, v, cnt)
        i += cnt
      }
      let mcv : Array[(@types.Value, Int32)] = []
      for j in 0..<top_len {
        if top_cnts[j] > 1 || ndv <= k_cap {
          mcv.push((Int(top_keys[j]), top_cnts[j]))
        }
      }
      let b = if nrows < b_cap { nrows } else { b_cap }
      let histogram : Array[@types.Value] = Array::make(b + 1, Null)
      for k in 0..<=b {
        histogram[k] = Int(data[hist_quantile_idx(k, b, nrows)])
      }
      return {
        ndv,
        null_count: 0,
        is_sorted_asc: true,
        min_val: Some(Int(data[0])),
        max_val: Some(Int(data[nrows - 1])),
        mcv,
        histogram,
      }
    }
  }

  // Extract global min/max in nrows/64 steps via `IntZoneMap` when available
  let mut any_valid = false
  let mut min_v = 0x7fffffff
  let mut max_v = -0x7fffffff - 1
  match synopsis {
    IntZoneMap(min_w~, max_w~, non_empty_w~) =>
      for w in 0..<non_empty_w.length() {
        if non_empty_w[w] {
          any_valid = true
          if min_w[w] < min_v {
            min_v = min_w[w]
          }
          if max_w[w] > max_v {
            max_v = max_w[w]
          }
        }
      }
    _ =>
      for r in 0..<nrows {
        if !has_nulls || @types.bitmap_is_valid(valid, r) {
          any_valid = true
          let v = data[r]
          if v < min_v {
            min_v = v
          }
          if v > max_v {
            max_v = v
          }
        }
      }
  }
  let n = if !has_nulls { nrows } else { count_valid_rows(valid, nrows) }
  if !any_valid || n == 0 {
    return all_null_col_stats(nrows)
  }

  let span64 = max_v.to_int64() - min_v.to_int64()
  if span64 >= 0L && span64 <= 65536L && span64 <= n.to_int64() * 8L + 256L {
    let span = span64.to_int()
    let counts = FixedArray::make(span + 1, 0)
    if !has_nulls {
      for r in 0..<nrows {
        counts[data[r] - min_v] += 1
      }
    } else {
      for w in 0..<valid.length() {
        let mut mask = masked_valid_word(valid, w, nrows)
        let base = w << 6
        if mask == 0xffffffffffffffffUL {
          for i in 0..<64 {
            counts[data[base + i] - min_v] += 1
          }
        } else {
          while mask != 0UL {
            let bit = mask.ctz()
            counts[data[base + bit] - min_v] += 1
            mask = mask & (mask - 1UL)
          }
        }
      }
    }
    let top_keys = FixedArray::make(k_cap, 0)
    let top_cnts = FixedArray::make(k_cap, 0)
    let mut top_len = 0
    let mut ndv = 0
    for d in 0..<=span {
      let c = counts[d]
      if c > 0 {
        ndv += 1
        top_len = push_top_int(top_keys, top_cnts, top_len, k_cap, min_v + d, c)
      }
    }
    let mcv : Array[(@types.Value, Int32)] = []
    for j in 0..<top_len {
      if top_cnts[j] > 1 || ndv <= k_cap {
        mcv.push((Int(top_keys[j]), top_cnts[j]))
      }
    }
    let b = if n < b_cap { n } else { b_cap }
    let histogram : Array[@types.Value] = Array::make(b + 1, Null)
    let mut cur_d = 0
    let mut cum_end = counts[0]
    for k in 0..<=b {
      let target = hist_quantile_idx(k, b, n)
      while cum_end <= target {
        cur_d += 1
        cum_end += counts[cur_d]
      }
      histogram[k] = Int(min_v + cur_d)
    }
    return {
      ndv,
      null_count: nrows - n,
      is_sorted_asc: sorted_asc,
      min_val: Some(Int(min_v)),
      max_val: Some(Int(max_v)),
      mcv,
      histogram,
    }
  }

  // Wide/sparse domain fallback (`span > 65536`): sort flat unboxed `Array[Int32]`
  let vals : Array[Int32] = Array::make(n, 0)
  if !has_nulls {
    for r in 0..<nrows {
      vals[r] = data[r]
    }
  } else {
    let mut out_i = 0
    for w in 0..<valid.length() {
      let mut mask = masked_valid_word(valid, w, nrows)
      let base = w << 6
      while mask != 0UL {
        let bit = mask.ctz()
        vals[out_i] = data[base + bit]
        out_i += 1
        mask = mask & (mask - 1UL)
      }
    }
  }
  vals.sort()
  let top_keys = FixedArray::make(k_cap, 0)
  let top_cnts = FixedArray::make(k_cap, 0)
  let mut top_len = 0
  let mut ndv = 0
  let mut i = 0
  while i < n {
    let v = vals[i]
    let mut cnt = 1
    while i + cnt < n && vals[i + cnt] == v {
      cnt += 1
    }
    ndv += 1
    top_len = push_top_int(top_keys, top_cnts, top_len, k_cap, v, cnt)
    i += cnt
  }
  let mcv : Array[(@types.Value, Int32)] = []
  for j in 0..<top_len {
    if top_cnts[j] > 1 || ndv <= k_cap {
      mcv.push((Int(top_keys[j]), top_cnts[j]))
    }
  }
  let b = if n < b_cap { n } else { b_cap }
  let histogram : Array[@types.Value] = Array::make(b + 1, Null)
  for k in 0..<=b {
    histogram[k] = Int(vals[hist_quantile_idx(k, b, n)])
  }
  {
    ndv,
    null_count: nrows - n,
    is_sorted_asc: sorted_asc,
    min_val: Some(Int(vals[0])),
    max_val: Some(Int(vals[n - 1])),
    mcv,
    histogram,
  }
}

///|
/// $O(N)$ zero-allocation statistics over `BoolCol`.
fn analyze_bool_col(
  nrows : Int32,
  sorted_asc : Bool,
  data : FixedArray[Bool],
  valid : FixedArray[UInt64],
  has_nulls : Bool,
  k_cap : Int32,
  b_cap : Int32,
) -> ColumnStats {
  if nrows == 0 {
    return ColumnStats::empty()
  }
  let mut false_cnt = 0
  let mut true_cnt = 0
  if !has_nulls {
    for r in 0..<nrows {
      if data[r] {
        true_cnt += 1
      }
    }
    false_cnt = nrows - true_cnt
  } else {
    for w in 0..<valid.length() {
      let mut mask = masked_valid_word(valid, w, nrows)
      let base = w << 6
      while mask != 0UL {
        let bit = mask.ctz()
        if data[base + bit] {
          true_cnt += 1
        } else {
          false_cnt += 1
        }
        mask = mask & (mask - 1UL)
      }
    }
  }
  let n = false_cnt + true_cnt
  if n == 0 {
    return all_null_col_stats(nrows)
  }
  let ndv = (if false_cnt > 0 { 1 } else { 0 }) +
    (if true_cnt > 0 { 1 } else { 0 })
  let min_val : @types.Value? = if false_cnt > 0 {
    Some(Bool(false))
  } else {
    Some(Bool(true))
  }
  let max_val : @types.Value? = if true_cnt > 0 {
    Some(Bool(true))
  } else {
    Some(Bool(false))
  }
  let mcv : Array[(@types.Value, Int32)] = []
  if k_cap > 0 {
    if false_cnt >= true_cnt {
      if false_cnt > 0 && (false_cnt > 1 || ndv <= k_cap) {
        mcv.push((Bool(false), false_cnt))
      }
      if mcv.length() < k_cap && true_cnt > 0 && (true_cnt > 1 || ndv <= k_cap) {
        mcv.push((Bool(true), true_cnt))
      }
    } else {
      if true_cnt > 0 && (true_cnt > 1 || ndv <= k_cap) {
        mcv.push((Bool(true), true_cnt))
      }
      if mcv.length() < k_cap &&
        false_cnt > 0 &&
        (false_cnt > 1 || ndv <= k_cap) {
        mcv.push((Bool(false), false_cnt))
      }
    }
  }
  let b = if n < b_cap { n } else { b_cap }
  let histogram : Array[@types.Value] = Array::make(b + 1, Null)
  for k in 0..<=b {
    let idx = hist_quantile_idx(k, b, n)
    histogram[k] = if idx < false_cnt { Bool(false) } else { Bool(true) }
  }
  {
    ndv,
    null_count: nrows - n,
    is_sorted_asc: sorted_asc,
    min_val,
    max_val,
    mcv,
    histogram,
  }
}

///|
/// Unboxed statistics over `FloatCol` with:
/// - $O(N)$ zero-alloc scan when `sorted_asc`
/// - $O(N)$ 256-slot IEEE-754 bit-pattern aggregator when distinct bit patterns `<= 128`
///   (`l_discount`, `l_tax`, `p_retailprice`)
/// - Unboxed `Array[Double]` sort fallback preserving `1e-9` `value_equiv` & `NaN`-last semantics.
fn analyze_float_col(
  nrows : Int32,
  sorted_asc : Bool,
  data : FixedArray[Double],
  valid : FixedArray[UInt64],
  has_nulls : Bool,
  k_cap : Int32,
  b_cap : Int32,
) -> ColumnStats {
  if nrows == 0 {
    return ColumnStats::empty()
  }
  if sorted_asc && !has_nulls {
    let top_vals = FixedArray::make(k_cap, 0.0)
    let top_cnts = FixedArray::make(k_cap, 0)
    let mut top_len = 0
    let mut ndv = 0
    let mut i = 0
    while i < nrows {
      let v = data[i]
      let mut cnt = 1
      while i + cnt < nrows && float_equiv(v, data[i + cnt]) {
        cnt += 1
      }
      ndv += 1
      top_len = push_top_float(top_vals, top_cnts, top_len, k_cap, v, cnt)
      i += cnt
    }
    let mcv : Array[(@types.Value, Int32)] = []
    for j in 0..<top_len {
      if top_cnts[j] > 1 || ndv <= k_cap {
        mcv.push((Float(top_vals[j]), top_cnts[j]))
      }
    }
    let b = if nrows < b_cap { nrows } else { b_cap }
    let histogram : Array[@types.Value] = Array::make(b + 1, Null)
    for k in 0..<=b {
      histogram[k] = Float(data[hist_quantile_idx(k, b, nrows)])
    }
    return {
      ndv,
      null_count: 0,
      is_sorted_asc: true,
      min_val: Some(Float(data[0])),
      max_val: Some(Float(data[nrows - 1])),
      mcv,
      histogram,
    }
  }

  let n = if !has_nulls { nrows } else { count_valid_rows(valid, nrows) }
  if n == 0 {
    return all_null_col_stats(nrows)
  }

  // O(N) quantized/low-NDV float fast path (up to 128 distinct IEEE-754 bit patterns)
  if n >= 64 {
    let ht_used = FixedArray::make(256, false)
    let ht_bits = FixedArray::make(256, 0UL)
    let ht_vals = FixedArray::make(256, 0.0)
    let ht_cnts = FixedArray::make(256, 0)
    let mut u_cnt = 0
    let mut overflowed = false
    if !has_nulls {
      for r in 0..<nrows {
        let x = data[r]
        let bits = if x.is_nan() {
          0x7ff8000000000000UL
        } else {
          x.reinterpret_as_uint64()
        }
        let mut slot = (((bits ^ (bits >> 32)).to_uint() * 0x9e3779b1U) & 255U).reinterpret_as_int()
        while ht_used[slot] && ht_bits[slot] != bits {
          slot = (slot + 1) & 255
        }
        if ht_used[slot] {
          ht_cnts[slot] += 1
        } else if u_cnt >= 128 {
          overflowed = true
          break
        } else {
          ht_used[slot] = true
          ht_bits[slot] = bits
          ht_vals[slot] = x
          ht_cnts[slot] = 1
          u_cnt += 1
        }
      }
    } else {
      for w in 0..<valid.length() {
        if overflowed {
          break
        }
        let mut mask = masked_valid_word(valid, w, nrows)
        let base = w << 6
        while mask != 0UL {
          let bit = mask.ctz()
          let x = data[base + bit]
          let bits = if x.is_nan() {
            0x7ff8000000000000UL
          } else {
            x.reinterpret_as_uint64()
          }
          let mut slot = (((bits ^ (bits >> 32)).to_uint() * 0x9e3779b1U) & 255U).reinterpret_as_int()
          while ht_used[slot] && ht_bits[slot] != bits {
            slot = (slot + 1) & 255
          }
          if ht_used[slot] {
            ht_cnts[slot] += 1
          } else if u_cnt >= 128 {
            overflowed = true
            break
          } else {
            ht_used[slot] = true
            ht_bits[slot] = bits
            ht_vals[slot] = x
            ht_cnts[slot] = 1
            u_cnt += 1
          }
          mask = mask & (mask - 1UL)
        }
      }
    }
    if !overflowed && u_cnt > 0 {
      let uniq : Array[(Double, Int32)] = Array::make(u_cnt, (0.0, 0))
      let mut ui = 0
      for s in 0..<256 {
        if ht_used[s] {
          uniq[ui] = (ht_vals[s], ht_cnts[s])
          ui += 1
        }
      }
      uniq.sort_by((a, b) => float_asc_cmp(a.0, b.0))
      let b = if n < b_cap { n } else { b_cap }
      let histogram : Array[@types.Value] = Array::make(b + 1, Null)
      let mut cur = 0
      let mut cum_end = uniq[0].1
      for k in 0..<=b {
        let target = hist_quantile_idx(k, b, n)
        while cum_end <= target {
          cur += 1
          cum_end += uniq[cur].1
        }
        histogram[k] = Float(uniq[cur].0)
      }
      let top_vals = FixedArray::make(k_cap, 0.0)
      let top_cnts = FixedArray::make(k_cap, 0)
      let mut top_len = 0
      let mut ndv = 0
      let mut i = 0
      while i < u_cnt {
        let v = uniq[i].0
        let mut cnt = uniq[i].1
        let mut step = 1
        while i + step < u_cnt && float_equiv(v, uniq[i + step].0) {
          cnt += uniq[i + step].1
          step += 1
        }
        ndv += 1
        top_len = push_top_float(top_vals, top_cnts, top_len, k_cap, v, cnt)
        i += step
      }
      let mcv : Array[(@types.Value, Int32)] = []
      for j in 0..<top_len {
        if top_cnts[j] > 1 || ndv <= k_cap {
          mcv.push((Float(top_vals[j]), top_cnts[j]))
        }
      }
      return {
        ndv,
        null_count: nrows - n,
        is_sorted_asc: sorted_asc,
        min_val: Some(Float(uniq[0].0)),
        max_val: Some(Float(uniq[u_cnt - 1].0)),
        mcv,
        histogram,
      }
    }
  }

  let vals : Array[Double] = Array::make(n, 0.0)
  if !has_nulls {
    for r in 0..<nrows {
      vals[r] = data[r]
    }
  } else {
    let mut out_i = 0
    for w in 0..<valid.length() {
      let mut mask = masked_valid_word(valid, w, nrows)
      let base = w << 6
      while mask != 0UL {
        let bit = mask.ctz()
        vals[out_i] = data[base + bit]
        out_i += 1
        mask = mask & (mask - 1UL)
      }
    }
  }
  vals.sort_by(float_asc_cmp)
  let top_vals = FixedArray::make(k_cap, 0.0)
  let top_cnts = FixedArray::make(k_cap, 0)
  let mut top_len = 0
  let mut ndv = 0
  let mut i = 0
  while i < n {
    let v = vals[i]
    let mut cnt = 1
    while i + cnt < n && float_equiv(v, vals[i + cnt]) {
      cnt += 1
    }
    ndv += 1
    top_len = push_top_float(top_vals, top_cnts, top_len, k_cap, v, cnt)
    i += cnt
  }
  let mcv : Array[(@types.Value, Int32)] = []
  for j in 0..<top_len {
    if top_cnts[j] > 1 || ndv <= k_cap {
      mcv.push((Float(top_vals[j]), top_cnts[j]))
    }
  }
  let b = if n < b_cap { n } else { b_cap }
  let histogram : Array[@types.Value] = Array::make(b + 1, Null)
  for k in 0..<=b {
    histogram[k] = Float(vals[hist_quantile_idx(k, b, n)])
  }
  {
    ndv,
    null_count: nrows - n,
    is_sorted_asc: sorted_asc,
    min_val: Some(Float(vals[0])),
    max_val: Some(Float(vals[n - 1])),
    mcv,
    histogram,
  }
}

///|
/// Fallback only for synthetic `DataType::TNull` columns storing heterogeneous `Value`s.
fn analyze_hetero_col_fallback(
  table : @types.Table,
  c_idx : Int32,
  k_cap : Int32,
  b_cap : Int32,
) -> ColumnStats {
  let nrows = table.row_count()
  let non_null : Array[@types.Value] = []
  let mut nulls = 0
  let mut sorted_asc = nrows > 0
  let mut prev_opt : @types.Value? = None
  for r in table.rows {
    let v = r[c_idx]
    if v is Null {
      nulls += 1
      sorted_asc = false
    } else {
      match prev_opt {
        Some(pv) =>
          match @types.sql_compare(pv, v) {
            Some(c) if c <= 0 => ()
            _ => sorted_asc = false
          }
        None => ()
      }
      prev_opt = Some(v)
      non_null.push(v)
    }
  }
  non_null.sort_by((a, b) => @types.value_order_cmp(a, b, true))
  let n = non_null.length()
  let min_val : @types.Value? = if n > 0 { Some(non_null[0]) } else { None }
  let max_val : @types.Value? = if n > 0 { Some(non_null[n - 1]) } else { None }
  let runs : Array[(@types.Value, Int32)] = []
  let mut i = 0
  while i < n {
    let v = non_null[i]
    let mut cnt = 1
    while i + cnt < n && @types.value_equiv(v, non_null[i + cnt]) {
      cnt += 1
    }
    runs.push((v, cnt))
    i += cnt
  }
  let ndv = runs.length()
  runs.sort_by((a, b) => b.1.compare(a.1))
  let mcv : Array[(@types.Value, Int32)] = []
  let limit_k = if runs.length() < k_cap { runs.length() } else { k_cap }
  for j in 0..<limit_k {
    if runs[j].1 > 1 || ndv <= k_cap {
      mcv.push(runs[j])
    }
  }
  let histogram : Array[@types.Value] = []
  if n > 0 {
    let b = if n < b_cap { n } else { b_cap }
    for k in 0..<=b {
      histogram.push(non_null[hist_quantile_idx(k, b, n)])
    }
  }
  {
    ndv,
    null_count: nulls,
    is_sorted_asc: sorted_asc,
    min_val,
    max_val,
    mcv,
    histogram,
  }
}

///|
/// Run `ANALYZE` on a single table directly over unboxed `ColTable` vectors,
/// indexes, and synopses to collect exact row counts, NDV, NULL count,
/// min/max bounds, Top-K Most-Common-Values (MCV), and Equi-Depth Histograms.
pub fn StatsCatalog::analyze_table(
  self : StatsCatalog,
  table : @types.Table,
  mcv_k~ : Int32 = 8,
  num_buckets~ : Int32 = 16,
) -> Unit {
  let ct = table.ensure_col_store()
  let nrows = ct.nrows
  let ncols = table.columns.length()
  let k_cap = if mcv_k < 0 { 0 } else { mcv_k }
  let b_cap = if num_buckets < 1 { 1 } else { num_buckets }
  let col_map : Map[String, ColumnStats] = Map([])
  let col_by_idx : FixedArray[ColumnStats?] = FixedArray::make(ncols, None)
  for c_idx in 0..<ncols {
    let col_def = table.columns[c_idx]
    let col_name = col_def.name.to_lower()
    let cs = if nrows == 0 {
      ColumnStats::empty()
    } else if col_def.col_type == TNull {
      analyze_hetero_col_fallback(table, c_idx, k_cap, b_cap)
    } else {
      let s_asc = ct.sorted_asc[c_idx]
      match ct.cols[c_idx] {
        StrCol(dict_ids~, dict_vals~, has_nulls~, ..) =>
          analyze_str_col(
            nrows, s_asc, dict_ids, dict_vals, has_nulls, k_cap, b_cap,
          )
        IntCol(data~, valid~, has_nulls~) =>
          analyze_int_col(
            nrows,
            s_asc,
            ct.indexes[c_idx],
            ct.synopses[c_idx],
            data,
            valid,
            has_nulls,
            k_cap,
            b_cap,
          )
        BoolCol(data~, valid~, has_nulls~) =>
          analyze_bool_col(nrows, s_asc, data, valid, has_nulls, k_cap, b_cap)
        FloatCol(data~, valid~, has_nulls~) =>
          analyze_float_col(nrows, s_asc, data, valid, has_nulls, k_cap, b_cap)
      }
    }
    col_map[col_name] = cs
    col_by_idx[c_idx] = Some(cs)
  }
  let tname = table.name.to_lower()
  self.tables[tname] = {
    table_name: tname,
    row_count: nrows,
    columns: col_map,
    col_by_idx,
  }
}

///|
/// Run `ANALYZE` across every table registered in `catalog`.
pub fn StatsCatalog::analyze_catalog(
  self : StatsCatalog,
  catalog : @types.Catalog,
) -> Unit {
  for _, tbl in catalog.tables {
    self.analyze_table(tbl)
  }
}

///|
/// Textbook naive heuristic cost estimator used before CBO (`O0`–`O2`).
pub fn naive_scan_cost(rows : Double, num_preds : Int32) -> @plan.PlanCost {
  let mut sel = 1.0
  for _ in 0..<num_preds {
    sel *= 0.33
  }
  let out_rows = if rows * sel < 1.0 && rows > 0.0 { 1.0 } else { rows * sel }
  let cpu = rows * (1.0 + 0.2 * num_preds.to_double())
  { est_rows: out_rows, total_cost: cpu, }
}
