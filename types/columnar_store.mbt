///|
/// Zero-Boxing Columnar Storage (`ColTable` / `ColVec`) with:
/// - 64-bit SWAR Validity Bitmaps (`FixedArray[UInt64]`)
/// - Dictionary-Encoded Strings (supporting zero-string-copy lazy `dict_ids` materialization)
/// - 64-Row Block Synopses (`IntZoneMap`, `FloatZoneMap`, `StrDictBloom`)
/// - $O(1)$ Clustered CSR Run-Offset Directory (`ClusteredCSR`) for sorted integer keys

///|
#derive(@debug.Debug)
pub(all) enum ColVec {
  IntCol(
    data~ : FixedArray[Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
  )
  FloatCol(
    data~ : FixedArray[Double],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
  )
  BoolCol(
    data~ : FixedArray[Bool],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
  )
  StrCol(
    data~ : FixedArray[String],
    dict_ids~ : FixedArray[Int32],
    dict_vals~ : Array[String],
    dict_lookup~ : Map[String, Int32],
    valid~ : FixedArray[UInt64],
    has_nulls~ : Bool,
  )
}

///|
/// Per-64-row-word min/max ZoneMap & dictionary-bloom synopses (`O6_LateMat`+).
#derive(@debug.Debug)
pub(all) enum ColSynopsis {
  IntZoneMap(
    min_w~ : FixedArray[Int32],
    max_w~ : FixedArray[Int32],
    non_empty_w~ : FixedArray[Bool],
  )
  FloatZoneMap(
    min_w~ : FixedArray[Double],
    max_w~ : FixedArray[Double],
    non_empty_w~ : FixedArray[Bool],
    has_nan_w~ : FixedArray[Bool],
  )
  StrDictBloom(bloom_w~ : FixedArray[UInt64], single_did_w~ : FixedArray[Int32])
  NoSynopsis
}

///|
/// $O(1)$ Compressed-Sparse-Row (CSR) run-offset directory for a verified ascending
/// non-null integer column with compact key span (`max_key - min_key <= 65536`).
/// Rows equal to `k` (`min_key <= k <= max_key`) occupy `[offsets[k - min_key] .. offsets[k - min_key + 1])`.
#derive(@debug.Debug)
pub(all) struct ClusteredCSR {
  col_idx : Int32
  min_key : Int32
  max_key : Int32
  offsets : FixedArray[Int32]
}

///|
/// Per-column direct integer index constructed lazily in `ColTable` for zero-build
/// PK lookups (`DenseIdentityPK`/`UniqueDirect`) and $O(1)$ CSR run-offset probes (`MultiCSR`).
#derive(@debug.Debug)
pub(all) enum ColIndex {
  NoIndex
  DenseIdentityPK(min_key~ : Int32, max_key~ : Int32)
  UniqueDirect(
    min_key~ : Int32,
    max_key~ : Int32,
    row_of_key~ : FixedArray[Int32],
  )
  MultiCSR(min_key~ : Int32, max_key~ : Int32, offsets~ : FixedArray[Int32])
}

///|
/// Unclustered CSR posting index (`offsets` of length `span + 2` + `row_ids` of non-null rows
/// in strictly ascending `r` order within each key bucket) built lazily on first FK join probe.
#derive(@debug.Debug)
pub(all) struct UnclusteredCSR {
  col_idx : Int32
  min_key : Int32
  max_key : Int32
  offsets : FixedArray[Int32]
  row_ids : FixedArray[Int32]
}

///|
#derive(@debug.Debug)
pub(all) enum LazyFKIndex {
  FKUnbuilt
  FKIneligible
  FKBuilt(UnclusteredCSR)
}

///|
#derive(@debug.Debug)
pub(all) struct ColTable {
  nrows : Int32
  cols : Array[ColVec]
  synopses : Array[ColSynopsis]
  csr : ClusteredCSR?
  indexes : Array[ColIndex]
  fk_csr : Array[LazyFKIndex]
  sorted_asc : FixedArray[Bool]
}

///|
pub fn valid_word_count(nrows : Int32) -> Int32 {
  if nrows <= 0 {
    0
  } else {
    @verified.swar_valid_word_count(nrows)
  }
}

///|
pub fn bitmap_is_valid(valid : FixedArray[UInt64], row_idx : Int32) -> Bool {
  ((valid[row_idx >> 6] >> (row_idx & 63)) & 1UL) != 0UL
}

///|
pub fn ColVec::is_valid(self : ColVec, row_idx : Int32) -> Bool {
  match self {
    IntCol(valid~, has_nulls~, ..)
    | FloatCol(valid~, has_nulls~, ..)
    | BoolCol(valid~, has_nulls~, ..)
    | StrCol(valid~, has_nulls~, ..) =>
      if !has_nulls {
        true
      } else if valid.length() == 0 {
        false
      } else {
        bitmap_is_valid(valid, row_idx)
      }
  }
}

///|
pub fn ColVec::get_str_at(self : ColVec, row_idx : Int32) -> String {
  match self {
    StrCol(data~, dict_ids~, dict_vals~, ..) =>
      if data.length() > row_idx {
        data[row_idx]
      } else {
        let did = dict_ids[row_idx]
        if did >= 0 {
          dict_vals[did]
        } else {
          ""
        }
      }
    _ => ""
  }
}

///|
pub fn ColVec::get_value(self : ColVec, row_idx : Int32) -> Value {
  match self {
    IntCol(data~, valid~, has_nulls~) =>
      if has_nulls && (valid.length() == 0 || !bitmap_is_valid(valid, row_idx)) {
        Null
      } else {
        Int(data[row_idx])
      }
    FloatCol(data~, valid~, has_nulls~) =>
      if has_nulls && !bitmap_is_valid(valid, row_idx) {
        Null
      } else {
        Float(data[row_idx])
      }
    BoolCol(data~, valid~, has_nulls~) =>
      if has_nulls && !bitmap_is_valid(valid, row_idx) {
        Null
      } else {
        Bool(data[row_idx])
      }
    StrCol(data~, dict_ids~, dict_vals~, valid~, has_nulls~, ..) =>
      if has_nulls && !bitmap_is_valid(valid, row_idx) {
        Null
      } else if data.length() > row_idx {
        Str(data[row_idx])
      } else {
        let did = dict_ids[row_idx]
        if did >= 0 {
          Str(dict_vals[did])
        } else {
          Null
        }
      }
  }
}

///|
/// Build or return the cached columnar layout (`ColTable` + `ColSynopsis` + `ClusteredCSR`).
/// Automatically invalidated on `Table::insert_row`.
pub fn Table::ensure_col_store(self : Table) -> ColTable {
  match self.col_store {
    Some(cs) => cs
    None => {
      let nrows = self.rows.length()
      let nwords = valid_word_count(nrows)
      let cols : Array[ColVec] = []
      let synopses : Array[ColSynopsis] = []
      let sorted_asc = FixedArray::make(self.columns.length(), false)
      let indexes : Array[ColIndex] = Array::make(
        self.columns.length(),
        NoIndex,
      )
      let mut csr : ClusteredCSR? = None
      for c_idx in 0..<self.columns.length() {
        let ctype = self.columns[c_idx].col_type
        let valid = FixedArray::make(nwords, 0UL)
        let mut has_nulls = false
        match ctype {
          TInt => {
            let data = FixedArray::make(nrows, 0)
            let min_w = FixedArray::make(nwords, 0x7fffffff)
            let max_w = FixedArray::make(nwords, -0x7fffffff - 1)
            let non_empty_w = FixedArray::make(nwords, false)
            let mut is_sorted_nonnull = nrows > 0
            let mut prev_v = -0x7fffffff - 1
            let mut min_all = 0x7fffffff
            let mut max_all = -0x7fffffff - 1
            let mut is_dense_id = nrows > 0
            let mut first_v = 0
            for r in 0..<nrows {
              let w = r >> 6
              match self.rows[r][c_idx] {
                Int(x) => {
                  data[r] = x
                  valid[w] = valid[w] | (1UL << (r & 63))
                  non_empty_w[w] = true
                  if x < min_w[w] {
                    min_w[w] = x
                  }
                  if x > max_w[w] {
                    max_w[w] = x
                  }
                  if x < min_all {
                    min_all = x
                  }
                  if x > max_all {
                    max_all = x
                  }
                  if r == 0 {
                    first_v = x
                  } else {
                    if x < prev_v {
                      is_sorted_nonnull = false
                    }
                    if x.to_int64() != first_v.to_int64() + r.to_int64() {
                      is_dense_id = false
                    }
                  }
                  prev_v = x
                }
                Null => {
                  has_nulls = true
                  is_sorted_nonnull = false
                  is_dense_id = false
                }
                _ => {
                  has_nulls = true
                  is_sorted_nonnull = false
                  is_dense_id = false
                }
              }
            }
            sorted_asc[c_idx] = is_sorted_nonnull && !has_nulls
            if !has_nulls && nrows > 0 {
              let span64 = max_all.to_int64() - min_all.to_int64()
              let mut built_offsets : FixedArray[Int32]? = None
              if is_dense_id {
                indexes[c_idx] = DenseIdentityPK(
                  min_key=min_all,
                  max_key=max_all,
                )
              } else if span64 >= 0L && span64 <= 65536L {
                let span = span64.to_int()
                let mut all_unique = false
                let mut row_of_key : FixedArray[Int32] = []
                if nrows <= span + 1 {
                  row_of_key = FixedArray::make(span + 1, -1)
                  all_unique = true
                  for r in 0..<nrows {
                    let d = data[r] - min_all
                    if row_of_key[d] >= 0 {
                      all_unique = false
                      break
                    }
                    row_of_key[d] = r
                  }
                }
                if all_unique {
                  indexes[c_idx] = UniqueDirect(
                    min_key=min_all,
                    max_key=max_all,
                    row_of_key~,
                  )
                } else if is_sorted_nonnull {
                  let offsets = FixedArray::make(span + 2, nrows)
                  offsets[0] = 0
                  let mut cur_d = 0
                  for r in 0..<nrows {
                    let d = data[r] - min_all
                    while cur_d < d {
                      cur_d += 1
                      offsets[cur_d] = r
                    }
                  }
                  while cur_d < span + 1 {
                    cur_d += 1
                    offsets[cur_d] = nrows
                  }
                  built_offsets = Some(offsets)
                  indexes[c_idx] = MultiCSR(
                    min_key=min_all,
                    max_key=max_all,
                    offsets~,
                  )
                }
              }
              if csr is None &&
                is_sorted_nonnull &&
                span64 >= 0L &&
                span64 <= 65536L {
                let offsets = match built_offsets {
                  Some(o) => o
                  None => {
                    let span = span64.to_int()
                    let o = FixedArray::make(span + 2, nrows)
                    o[0] = 0
                    let mut cur_d = 0
                    for r in 0..<nrows {
                      let d = data[r] - min_all
                      while cur_d < d {
                        cur_d += 1
                        o[cur_d] = r
                      }
                    }
                    while cur_d < span + 1 {
                      cur_d += 1
                      o[cur_d] = nrows
                    }
                    o
                  }
                }
                csr = Some({
                  col_idx: c_idx,
                  min_key: min_all,
                  max_key: max_all,
                  offsets,
                })
              }
            }
            cols.push(IntCol(data~, valid~, has_nulls~))
            synopses.push(IntZoneMap(min_w~, max_w~, non_empty_w~))
          }
          TFloat => {
            let data = FixedArray::make(nrows, 0.0)
            let min_w = FixedArray::make(nwords, 0.0)
            let max_w = FixedArray::make(nwords, 0.0)
            let non_empty_w = FixedArray::make(nwords, false)
            let has_nan_w = FixedArray::make(nwords, false)
            let mut is_sorted_nonnull = nrows > 0
            let mut prev_f = 0.0
            for r in 0..<nrows {
              let w = r >> 6
              let xf_opt : Double? = match self.rows[r][c_idx] {
                Float(x) => Some(x)
                Int(x) => Some(x.to_double())
                Null => {
                  has_nulls = true
                  is_sorted_nonnull = false
                  None
                }
                _ => {
                  has_nulls = true
                  is_sorted_nonnull = false
                  None
                }
              }
              match xf_opt {
                Some(xf) => {
                  data[r] = xf
                  valid[w] = valid[w] | (1UL << (r & 63))
                  if xf.is_nan() {
                    has_nan_w[w] = true
                    non_empty_w[w] = true
                    is_sorted_nonnull = false
                  } else {
                    if !non_empty_w[w] || has_nan_w[w] {
                      if !non_empty_w[w] {
                        min_w[w] = xf
                        max_w[w] = xf
                      } else {
                        if xf < min_w[w] {
                          min_w[w] = xf
                        }
                        if xf > max_w[w] {
                          max_w[w] = xf
                        }
                      }
                      non_empty_w[w] = true
                    } else {
                      if xf < min_w[w] {
                        min_w[w] = xf
                      }
                      if xf > max_w[w] {
                        max_w[w] = xf
                      }
                    }
                    if r > 0 && xf < prev_f {
                      is_sorted_nonnull = false
                    }
                    prev_f = xf
                  }
                }
                None => ()
              }
            }
            sorted_asc[c_idx] = is_sorted_nonnull && !has_nulls
            cols.push(FloatCol(data~, valid~, has_nulls~))
            synopses.push(
              FloatZoneMap(min_w~, max_w~, non_empty_w~, has_nan_w~),
            )
          }
          TBool => {
            let data = FixedArray::make(nrows, false)
            let mut is_sorted_nonnull = nrows > 0
            let mut prev_b = false
            for r in 0..<nrows {
              match self.rows[r][c_idx] {
                Bool(b) => {
                  data[r] = b
                  valid[r >> 6] = valid[r >> 6] | (1UL << (r & 63))
                  if r > 0 && prev_b && !b {
                    is_sorted_nonnull = false
                  }
                  prev_b = b
                }
                Null => {
                  has_nulls = true
                  is_sorted_nonnull = false
                }
                _ => {
                  has_nulls = true
                  is_sorted_nonnull = false
                }
              }
            }
            sorted_asc[c_idx] = is_sorted_nonnull && !has_nulls
            cols.push(BoolCol(data~, valid~, has_nulls~))
            synopses.push(NoSynopsis)
          }
          TStr | TNull => {
            let dict_ids = FixedArray::make(nrows, -1)
            let dict_vals : Array[String] = []
            let dict_lookup : Map[String, Int32] = Map([])
            let bloom_w = FixedArray::make(nwords, 0UL)
            let single_did_w = FixedArray::make(nwords, -2)
            let mut is_sorted_nonnull = nrows > 0
            let mut prev_s = ""
            for r in 0..<nrows {
              let w = r >> 6
              match self.rows[r][c_idx] {
                Str(s) => {
                  let did = match dict_lookup.get(s) {
                    Some(id) => id
                    None => {
                      let nid = dict_vals.length()
                      dict_vals.push(s)
                      dict_lookup[s] = nid
                      nid
                    }
                  }
                  dict_ids[r] = did
                  valid[w] = valid[w] | (1UL << (r & 63))
                  if r > 0 && s.lexical_compare(prev_s) < 0 {
                    is_sorted_nonnull = false
                  }
                  prev_s = s
                }
                Null => {
                  has_nulls = true
                  is_sorted_nonnull = false
                }
                _ => {
                  has_nulls = true
                  is_sorted_nonnull = false
                }
              }
            }
            let dlen = dict_vals.length()
            let sorted_order : Array[Int32] = Array::make(dlen, 0)
            for i in 0..<dlen {
              sorted_order[i] = i
            }
            if dlen > 1 {
              sorted_order.sort_by((a, b) => {
                dict_vals[a].lexical_compare(dict_vals[b])
              })
            }
            let sorted_vals : Array[String] = Array::make(dlen, "")
            let old_to_new = FixedArray::make(dlen, 0)
            let sorted_lookup : Map[String, Int32] = Map([])
            for new_id in 0..<dlen {
              let old_id = sorted_order[new_id]
              let sv = dict_vals[old_id]
              sorted_vals[new_id] = sv
              old_to_new[old_id] = new_id
              sorted_lookup[sv] = new_id
            }
            for r in 0..<nrows {
              let oid = dict_ids[r]
              if oid >= 0 {
                let nid = old_to_new[oid]
                dict_ids[r] = nid
                let w = r >> 6
                bloom_w[w] = bloom_w[w] | (1UL << (nid & 63))
                let prev_sd = single_did_w[w]
                if prev_sd == -2 {
                  single_did_w[w] = nid
                } else if prev_sd != nid {
                  single_did_w[w] = -1
                }
              }
            }
            sorted_asc[c_idx] = is_sorted_nonnull && !has_nulls
            cols.push(
              StrCol(
                data=[],
                dict_ids~,
                dict_vals=sorted_vals,
                dict_lookup=sorted_lookup,
                valid~,
                has_nulls~,
              ),
            )
            synopses.push(StrDictBloom(bloom_w~, single_did_w~))
          }
        }
      }
      let fk_csr : Array[LazyFKIndex] = Array::make(
        self.columns.length(),
        FKUnbuilt,
      )
      let built : ColTable = {
        nrows,
        cols,
        synopses,
        csr,
        indexes,
        fk_csr,
        sorted_asc,
      }
      self.col_store = Some(built)
      self.col_epoch = alloc_col_store_epoch()
      built
    }
  }
}

///|
/// Fast $O(\text{nwords})$ ZoneMap check returning `(eligible, min_key, max_key)` for `UnclusteredCSR`
/// without allocating or scanning rows until the cost guard approves the FK probe.
pub fn ColTable::peek_fk_csr_domain(
  self : ColTable,
  col_idx : Int32,
) -> (Bool, Int32, Int32) {
  if col_idx < 0 || col_idx >= self.cols.length() || self.nrows <= 0 {
    return (false, 0, -1)
  }
  match self.fk_csr[col_idx] {
    FKBuilt(u) => return (true, u.min_key, u.max_key)
    FKIneligible => return (false, 0, -1)
    FKUnbuilt => ()
  }
  if !(self.cols[col_idx] is IntCol(..)) {
    self.fk_csr[col_idx] = FKIneligible
    return (false, 0, -1)
  }
  match self.synopses[col_idx] {
    IntZoneMap(min_w~, max_w~, non_empty_w~) => {
      let nw = non_empty_w.length()
      let mut mn = 0x7fffffff
      let mut mx = -0x7fffffff - 1
      let mut any = false
      for w in 0..<nw {
        if non_empty_w[w] {
          if min_w[w] < mn {
            mn = min_w[w]
          }
          if max_w[w] > mx {
            mx = max_w[w]
          }
          any = true
        }
      }
      if !any {
        self.fk_csr[col_idx] = FKIneligible
        return (false, 0, -1)
      }
      let span64 = mx.to_int64() - mn.to_int64()
      if span64 < 0L || span64 > 65536L {
        self.fk_csr[col_idx] = FKIneligible
        return (false, 0, -1)
      }
      (true, mn, mx)
    }
    _ => {
      self.fk_csr[col_idx] = FKIneligible
      (false, 0, -1)
    }
  }
}

///|
/// Build or return the cached `UnclusteredCSR` posting list for `col_idx` using a
/// zero-extra-array 2-pass linear counting sort + in-place prefix-sum shift.
pub fn ColTable::ensure_fk_csr(
  self : ColTable,
  col_idx : Int32,
) -> UnclusteredCSR? {
  if col_idx < 0 || col_idx >= self.fk_csr.length() {
    return None
  }
  match self.fk_csr[col_idx] {
    FKBuilt(u) => return Some(u)
    FKIneligible => return None
    FKUnbuilt => ()
  }
  let (ok, min_key, max_key) = self.peek_fk_csr_domain(col_idx)
  if !ok {
    return None
  }
  match self.cols[col_idx] {
    IntCol(data~, valid~, has_nulls~) => {
      let min_u = min_key.reinterpret_as_uint()
      let span = (max_key.reinterpret_as_uint() - min_u).reinterpret_as_int()
      let offsets = FixedArray::make(span + 2, 0)
      let nrows = self.nrows
      if !has_nulls {
        for r in 0..<nrows {
          let d = (data[r].reinterpret_as_uint() - min_u).reinterpret_as_int()
          offsets[d] += 1
        }
      } else {
        for r in 0..<nrows {
          if bitmap_is_valid(valid, r) {
            let d = (data[r].reinterpret_as_uint() - min_u).reinterpret_as_int()
            offsets[d] += 1
          }
        }
      }
      let mut total = 0
      for d in 0..<=span {
        let c = offsets[d]
        offsets[d] = total
        total += c
      }
      offsets[span + 1] = total
      let row_ids = FixedArray::make(total, 0)
      if !has_nulls {
        for r in 0..<nrows {
          let d = (data[r].reinterpret_as_uint() - min_u).reinterpret_as_int()
          let pos = offsets[d]
          row_ids[pos] = r
          offsets[d] = pos + 1
        }
      } else {
        for r in 0..<nrows {
          if bitmap_is_valid(valid, r) {
            let d = (data[r].reinterpret_as_uint() - min_u).reinterpret_as_int()
            let pos = offsets[d]
            row_ids[pos] = r
            offsets[d] = pos + 1
          }
        }
      }
      let mut d = span
      while d > 0 {
        offsets[d] = offsets[d - 1]
        d -= 1
      }
      offsets[0] = 0
      let u : UnclusteredCSR = { col_idx, min_key, max_key, offsets, row_ids, }
      self.fk_csr[col_idx] = FKBuilt(u)
      Some(u)
    }
    _ => {
      self.fk_csr[col_idx] = FKIneligible
      None
    }
  }
}
