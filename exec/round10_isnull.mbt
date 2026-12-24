///|
/// Round 10 (`R10-3`): `IS NULL` / `IS NOT NULL` Valid-Bitmap Index Probe.
/// Pure bitmap helpers shared by `exec/latemat.mbt` (O5/O6) and `exec/holistic.mbt` (O7/O8).

///|
fn null_word_bits(
  valid : FixedArray[UInt64],
  has_nulls : Bool,
  w : Int32,
  want_null : Bool,
) -> UInt64 {
  if !has_nulls {
    if want_null {
      0UL
    } else {
      0xffffffffffffffffUL
    }
  } else if valid.length() == 0 || w < 0 || w >= valid.length() {
    if want_null {
      0xffffffffffffffffUL
    } else {
      0UL
    }
  } else {
    let vw = valid[w]
    if want_null {
      vw.lnot()
    } else {
      vw
    }
  }
}

///|
fn word_mask(lo_bit : Int32, hi_bit : Int32) -> UInt64 {
  if lo_bit <= 0 && hi_bit >= 64 {
    0xffffffffffffffffUL
  } else {
    let hi_m = if hi_bit >= 64 {
      0xffffffffffffffffUL
    } else if hi_bit <= 0 {
      0UL
    } else {
      (1UL << hi_bit) - 1UL
    }
    let lo_m = if lo_bit <= 0 {
      0UL
    } else if lo_bit >= 64 {
      0xffffffffffffffffUL
    } else {
      (1UL << lo_bit) - 1UL
    }
    hi_m ^ lo_m
  }
}

///|
fn null_probe_word_rows(
  valid : FixedArray[UInt64],
  has_nulls : Bool,
  w : Int32,
  base : Int32,
  b_lo : Int32,
  b_hi : Int32,
  want_null : Bool,
) -> UInt64 {
  null_word_bits(valid, has_nulls, w, want_null) &
  word_mask(b_lo - base, b_hi - base)
}

///|
fn null_probe_synopsis(
  valid : FixedArray[UInt64],
  has_nulls : Bool,
  w : Int32,
  want_null : Bool,
) -> Int32 {
  if !has_nulls {
    if want_null {
      -1
    } else {
      1
    }
  } else {
    let vw = if valid.length() == 0 || w < 0 || w >= valid.length() {
      0UL
    } else {
      valid[w]
    }
    if want_null {
      if vw == 0UL {
        1
      } else if vw == 0xffffffffffffffffUL {
        -1
      } else {
        0
      }
    } else if vw == 0UL {
      -1
    } else if vw == 0xffffffffffffffffUL {
      1
    } else {
      0
    }
  }
}

///|
fn null_probe_truth(is_null : Bool, want_null : Bool) -> Bool {
  @verified.is_null_probe_3vl(is_null, !want_null) == 1
}

///|
fn check_fast_pred_synopsis(
  fp : FastColPred,
  proj_cols : Array[@types.ColVec],
  proj_syns : Array[@types.ColSynopsis],
  w : Int32,
  enable_zm : Bool,
) -> Int32 {
  if !enable_zm {
    return 0
  }
  match fp {
    ColIsNull(slot~) =>
      match proj_cols[slot] {
        IntCol(valid~, has_nulls~, ..)
        | FloatCol(valid~, has_nulls~, ..)
        | BoolCol(valid~, has_nulls~, ..)
        | StrCol(valid~, has_nulls~, ..) =>
          null_probe_synopsis(valid, has_nulls, w, true)
      }
    ColIsNotNull(slot~) =>
      match proj_cols[slot] {
        IntCol(valid~, has_nulls~, ..)
        | FloatCol(valid~, has_nulls~, ..)
        | BoolCol(valid~, has_nulls~, ..)
        | StrCol(valid~, has_nulls~, ..) =>
          null_probe_synopsis(valid, has_nulls, w, false)
      }
    _ => check_word_synopsis(fp, proj_syns, w, enable_zm)
  }
}

///|
/// Bitmap-probe `IS NULL` / `IS NOT NULL` over `[s0, e0)` of a base-table column.
/// Returns `(selected_rows, words_inspected, matching_rows)`.
pub fn collect_null_rows(
  valid : FixedArray[UInt64],
  has_nulls : Bool,
  nrows : Int32,
  s0 : Int32,
  e0 : Int32,
  want_null : Bool,
) -> (FixedArray[Int32], Int32, Int32) {
  let start = if s0 < 0 { 0 } else { s0 }
  let end = if e0 > nrows { nrows } else { e0 }
  if start >= end {
    return ([], 0, 0)
  }
  let span = end - start
  if !has_nulls {
    if want_null {
      return ([], 0, 0)
    }
    let rows = FixedArray::make(span, 0)
    for i in 0..<span {
      rows[i] = start + i
    }
    return (
      rows,
      @types.valid_word_count(span),
      @verified.is_null_probe_complement(0, span),
    )
  }
  let buf = FixedArray::make(span, 0)
  let mut out = 0
  let mut words = 0
  let mut base = start >> 6 << 6
  while base < end {
    let w = base >> 6
    let b_lo = if start > base { start } else { base }
    let b_hi = if end < base + 64 { end } else { base + 64 }
    let bits = null_probe_word_rows(
      valid, has_nulls, w, base, b_lo, b_hi, want_null,
    )
    words += 1
    let mut rem = bits
    while rem != 0UL {
      let b = rem.ctz()
      buf[out] = base + b
      out += 1
      rem = rem & (rem - 1UL)
    }
    base += 64
  }
  if out == span {
    return (buf, words, out)
  }
  let trimmed = FixedArray::make(out, 0)
  for i in 0..<out {
    trimmed[i] = buf[i]
  }
  (trimmed, words, out)
}

///|
/// Count NULLs in a base-table column from its validity bitmap (NaN and `''` are non-NULL).
pub fn col_null_count(ct : @types.ColTable, col_idx : Int32) -> Int32 {
  if ct.nrows <= 0 || col_idx < 0 || col_idx >= ct.cols.length() {
    return 0
  }
  match ct.cols[col_idx] {
    IntCol(valid~, has_nulls~, ..)
    | FloatCol(valid~, has_nulls~, ..)
    | BoolCol(valid~, has_nulls~, ..)
    | StrCol(valid~, has_nulls~, ..) =>
      if !has_nulls {
        0
      } else if valid.length() == 0 {
        ct.nrows
      } else {
        let nw = @types.valid_word_count(ct.nrows)
        let mut non_null = 0
        for w in 0..<nw {
          let rem = ct.nrows - (w << 6)
          let raw = if w < valid.length() { valid[w] } else { 0UL }
          let word = if rem < 64 { raw & ((1UL << rem) - 1UL) } else { raw }
          non_null += word.popcnt()
        }
        @verified.is_null_probe_complement(non_null, ct.nrows)
      }
  }
}
