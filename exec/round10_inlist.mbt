///|
/// Round 10 (`R10-1` — IN-list hash set): shared set representation and probes for
/// filter/join predicate contexts (`O5`/`O6` `FastColPred::InSet` and `O7`/`O8`
/// `HBoundPred::BPInSet`). Preserves exact ANSI 3-valued semantics for NULL/NaN and
/// incompatible literal types.

///|
priv enum InSetRepr {
  InSetInt(sorted~ : FixedArray[Double])
  InSetIntHash(
    cap~ : Int32,
    keys~ : FixedArray[Int32],
    used~ : FixedArray[Bool],
  )
  InSetFloat(sorted~ : FixedArray[Double])
  InSetStr(bits~ : FixedArray[UInt64], dict_len~ : Int32)
  InSetBool(has_true~ : Bool, has_false~ : Bool)
}

///|
fn in_set_sort_dedup_doubles(vals : Array[Double]) -> FixedArray[Double] {
  let n = vals.length()
  if n == 0 {
    return []
  }
  vals.sort_by((a, b) => if a < b { -1 } else if a > b { 1 } else { 0 })
  let mut uniq = 1
  for i in 1..<n {
    if vals[i] != vals[uniq - 1] {
      vals[uniq] = vals[i]
      uniq += 1
    }
  }
  let out = FixedArray::make(uniq, 0.0)
  for i in 0..<uniq {
    out[i] = vals[i]
  }
  out
}

///|
fn in_set_contains_double(sorted : FixedArray[Double], x : Double) -> Bool {
  if x.is_nan() {
    return false
  }
  let mut lo = 0
  let mut hi = sorted.length()
  while lo < hi {
    let mid = lo + ((hi - lo) >> 1)
    let v = sorted[mid]
    if v < x {
      lo = mid + 1
    } else if v > x {
      hi = mid
    } else {
      return true
    }
  }
  false
}

///|
fn in_set_contains_bit(
  bits : FixedArray[UInt64],
  dict_len : Int32,
  did : Int32,
) -> Bool {
  if did < 0 || did >= dict_len {
    return false
  }
  let w = did >> 6
  if w < 0 || w >= bits.length() {
    return false
  }
  ((bits[w] >> (did & 63)) & 1UL) != 0UL
}

///|
fn in_set_pass(matched : Bool, has_unknown : Bool, negated : Bool) -> Bool {
  @verified.in_list_3vl_result(matched, has_unknown, negated) == 1
}

///|
fn build_in_set_repr(
  cv : @types.ColVec,
  values : Array[@types.Value],
) -> (InSetRepr, Bool) {
  match cv {
    IntCol(..) => {
      let nums : Array[Double] = []
      let mut has_unknown = false
      let mut all_int = true
      for v in values {
        match v {
          Int(i) => nums.push(i.to_double())
          Float(f) =>
            if f.is_nan() {
              has_unknown = true
            } else {
              nums.push(f)
              all_int = false
            }
          _ => has_unknown = true
        }
      }
      if all_int && nums.length() >= 8 {
        let cap = next_pow2_cap(nums.length())
        let keys = FixedArray::make(cap, 0)
        let used = FixedArray::make(cap, false)
        for v in values {
          match v {
            Int(i) => {
              let h = hash_i32_fast(i) & (cap - 1)
              let mut step = 0
              while step < cap {
                let slot = @verified.in_list_hash_probe_slot(h, step, cap)
                if !used[slot] {
                  used[slot] = true
                  keys[slot] = i
                  break
                }
                if keys[slot] == i {
                  break
                }
                step += 1
              }
            }
            _ => ()
          }
        }
        (InSetIntHash(cap~, keys~, used~), has_unknown)
      } else {
        (InSetInt(sorted=in_set_sort_dedup_doubles(nums)), has_unknown)
      }
    }
    FloatCol(..) => {
      let nums : Array[Double] = []
      let mut has_unknown = false
      for v in values {
        match v {
          Int(i) => nums.push(i.to_double())
          Float(f) => if f.is_nan() { has_unknown = true } else { nums.push(f) }
          _ => has_unknown = true
        }
      }
      (InSetFloat(sorted=in_set_sort_dedup_doubles(nums)), has_unknown)
    }
    StrCol(dict_lookup~, dict_vals~, ..) => {
      let dlen = dict_vals.length()
      let bits = FixedArray::make(@types.valid_word_count(dlen), 0UL)
      let mut has_unknown = false
      for v in values {
        match v {
          Str(s) =>
            match dict_lookup.get(s) {
              Some(did) =>
                if did >= 0 && did < dlen {
                  bits[did >> 6] = bits[did >> 6] | (1UL << (did & 63))
                }
              None => ()
            }
          _ => has_unknown = true
        }
      }
      (InSetStr(bits~, dict_len=dlen), has_unknown)
    }
    BoolCol(..) => {
      let mut has_true = false
      let mut has_false = false
      let mut has_unknown = false
      for v in values {
        match v {
          Bool(true) => has_true = true
          Bool(false) => has_false = true
          _ => has_unknown = true
        }
      }
      (InSetBool(has_true~, has_false~), has_unknown)
    }
  }
}

///|
fn build_in_set_repr_for_col(
  ctype : @types.DataType,
  cv : @types.ColVec,
  values : Array[@types.Value],
) -> (InSetRepr, Bool)? {
  match (ctype, cv) {
    (TInt, IntCol(..))
    | (TFloat, FloatCol(..))
    | (TStr, StrCol(..))
    | (TBool, BoolCol(..)) => Some(build_in_set_repr(cv, values))
    _ => None
  }
}

///|
/// Evaluate a literal-int IN-list via the verified linear member find.
/// Returns `None` when any list item is not an integer literal.
pub fn in_list_eval_int_literals(
  list : Array[@plan.PExpr],
  x : Int32,
  negated : Bool,
) -> Bool? {
  let n = list.length()
  let lits = FixedArray::make(n, 0)
  for i in 0..<n {
    match list[i] {
      PLit(Int(v)) => lits[i] = v
      _ => return None
    }
  }
  let idx = @verified.in_list_find_verified(lits, x)
  Some(if idx >= 0 { !negated } else { negated })
}

///|
fn in_set_pass_row(
  set : InSetRepr,
  has_unknown : Bool,
  negated : Bool,
  cv : @types.ColVec,
  r : Int32,
) -> Bool {
  match (set, cv) {
    (InSetInt(sorted~), IntCol(data~, valid~, has_nulls~)) =>
      if has_nulls && (valid.length() == 0 || !@types.bitmap_is_valid(valid, r)) {
        false
      } else {
        in_set_pass(
          in_set_contains_double(sorted, data[r].to_double()),
          has_unknown,
          negated,
        )
      }
    (InSetIntHash(cap~, keys~, used~), IntCol(data~, valid~, has_nulls~)) =>
      if has_nulls && (valid.length() == 0 || !@types.bitmap_is_valid(valid, r)) {
        false
      } else {
        let x = data[r]
        let h = hash_i32_fast(x) & (cap - 1)
        let mut step = 0
        let mut found = false
        while step < cap {
          let slot = @verified.in_list_hash_probe_slot(h, step, cap)
          if !used[slot] {
            break
          }
          if keys[slot] == x {
            found = true
            break
          }
          step += 1
        }
        in_set_pass(found, has_unknown, negated)
      }
    (InSetFloat(sorted~), FloatCol(data~, valid~, has_nulls~)) =>
      if has_nulls && (valid.length() == 0 || !@types.bitmap_is_valid(valid, r)) {
        false
      } else {
        let x = data[r]
        !x.is_nan() &&
        in_set_pass(in_set_contains_double(sorted, x), has_unknown, negated)
      }
    (InSetStr(bits~, dict_len~), StrCol(dict_ids~, valid~, has_nulls~, ..)) =>
      if has_nulls && (valid.length() == 0 || !@types.bitmap_is_valid(valid, r)) {
        false
      } else {
        in_set_pass(
          in_set_contains_bit(bits, dict_len, dict_ids[r]),
          has_unknown,
          negated,
        )
      }
    (InSetBool(has_true~, has_false~), BoolCol(data~, valid~, has_nulls~)) =>
      if has_nulls && (valid.length() == 0 || !@types.bitmap_is_valid(valid, r)) {
        false
      } else {
        in_set_pass(
          if data[r] {
            has_true
          } else {
            has_false
          },
          has_unknown,
          negated,
        )
      }
    _ => false
  }
}

///|
fn in_set_word_mask(
  set : InSetRepr,
  has_unknown : Bool,
  negated : Bool,
  cv : @types.ColVec,
  base : Int32,
  mask : UInt64,
) -> UInt64 {
  let mut rem = mask
  let mut nm = 0UL
  while rem != 0UL {
    let b = rem.ctz()
    if in_set_pass_row(set, has_unknown, negated, cv, base + b) {
      nm = nm | (1UL << b)
    }
    rem = rem & (rem - 1UL)
  }
  nm
}

///|
fn in_set_scan_direct(
  set : InSetRepr,
  has_unknown : Bool,
  negated : Bool,
  cv : @types.ColVec,
  start_idx : Int32,
  end_idx : Int32,
  zonemap_csr : Bool,
  sel_buf : FixedArray[Int32],
  stats : @types.ExecStats,
) -> Int32 {
  let mut sel_cnt = 0
  let mut base = start_idx >> 6 << 6
  while base < end_idx {
    stats.rows_scanned += 1
    if !zonemap_csr {
      stats.predicate_evals += 1
    }
    let b_lo = if start_idx > base { start_idx } else { base }
    let b_hi = if end_idx < base + 64 { end_idx } else { base + 64 }
    stats.logical_rows_scanned += b_hi - b_lo
    for r in b_lo..<b_hi {
      if in_set_pass_row(set, has_unknown, negated, cv, r) {
        sel_buf[sel_cnt] = r
        sel_cnt += 1
      }
    }
    base += 64
  }
  sel_cnt
}
