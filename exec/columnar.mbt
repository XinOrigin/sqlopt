///|
/// Round 5 (`O5_Vectorized`): Zero-Boxing Columnar Vectorized Execution Engine
/// - 64-bit SWAR validity-bitmap & dictionary-ID scan filtering (`ColBatch`)
/// - Flat `FixedArray[Int32]` chained index hash joins (zero `Map` / tuple boxing)
/// - Unboxed SIMD/vector-friendly `FixedArray[Double]` arithmetic (`a * (1.0 - b)`, `COALESCE`, `CASE`)
/// - Direct dictionary-indexed & packed-`Int64` open-addressing vectorized aggregation
/// - Seamless fallback bridge to `exec_plan_rows` for general expressions

///|
priv struct ColBatch {
  len : Int32
  cols : Array[@types.ColVec]
}

///|
pub fn plan_uses_columnar(plan : @plan.PhysicalPlan) -> Bool {
  match plan {
    PSeqScan(use_columnar~, ..) => use_columnar
    PFilter(input~, ..)
    | PProject(input~, ..)
    | PHashAggregate(input~, ..)
    | PStreamAggregate(input~, ..)
    | PSort(input~, ..)
    | PDistinct(input~, ..)
    | PLimit(input~, ..)
    | PWindow(input~, ..) => plan_uses_columnar(input)
    PHashJoin(left~, right~, ..)
    | PMergeJoin(left~, right~, ..)
    | PNestedLoopJoin(left~, right~, ..) =>
      plan_uses_columnar(left) || plan_uses_columnar(right)
    PVectorTier(..) => true
    PSingleRow(..) => false
    PSetOp(..) => false
  }
}

///|
fn set_valid_bit(valid : FixedArray[UInt64], idx : Int32) -> Unit {
  valid[idx >> 6] = valid[idx >> 6] | (1UL << (idx & 63))
}

///|
fn batch_to_rows(batch : ColBatch) -> Array[Array[@types.Value]] {
  let n = batch.len
  let m = batch.cols.length()
  let out : Array[Array[@types.Value]] = Array::make(n, [])
  for r in 0..<n {
    let row = Array::make(m, @types.Value::Null)
    for c in 0..<m {
      row[c] = batch.cols[c].get_value(r)
    }
    out[r] = row
  }
  out
}

///|
fn rows_to_batch(rows : Array[Array[@types.Value]]) -> ColBatch {
  let n = rows.length()
  if n == 0 {
    return { len: 0, cols: [], }
  }
  let m = rows[0].length()
  let nwords = @types.valid_word_count(n)
  let cols : Array[@types.ColVec] = []
  for c in 0..<m {
    // Infer column storage type across all rows (widening mixed Int+Float to Float!)
    let mut ctype = @types.DataType::TInt
    let mut saw_non_null = false
    for r in 0..<n {
      let dt = rows[r][c].data_type()
      if dt != TNull {
        if !saw_non_null {
          ctype = dt
          saw_non_null = true
        } else if (ctype == TInt && dt == TFloat) ||
          (ctype == TFloat && dt == TInt) {
          ctype = TFloat
        }
      }
    }
    let valid = FixedArray::make(nwords, 0UL)
    let mut has_nulls = false
    match ctype {
      TInt => {
        let data = FixedArray::make(n, 0)
        for r in 0..<n {
          match rows[r][c] {
            Int(x) => {
              data[r] = x
              set_valid_bit(valid, r)
            }
            _ => has_nulls = true
          }
        }
        cols.push(IntCol(data~, valid~, has_nulls~))
      }
      TFloat => {
        let data = FixedArray::make(n, 0.0)
        for r in 0..<n {
          match rows[r][c] {
            Float(x) => {
              data[r] = x
              set_valid_bit(valid, r)
            }
            Int(x) => {
              data[r] = x.to_double()
              set_valid_bit(valid, r)
            }
            _ => has_nulls = true
          }
        }
        cols.push(FloatCol(data~, valid~, has_nulls~))
      }
      TBool => {
        let data = FixedArray::make(n, false)
        for r in 0..<n {
          match rows[r][c] {
            Bool(b) => {
              data[r] = b
              set_valid_bit(valid, r)
            }
            _ => has_nulls = true
          }
        }
        cols.push(BoolCol(data~, valid~, has_nulls~))
      }
      TStr | TNull => {
        let empty_str_arr : FixedArray[String] = []
        let dict_ids = FixedArray::make(n, -1)
        let dict_vals : Array[String] = []
        let dict_lookup : Map[String, Int32] = Map([])
        for r in 0..<n {
          match rows[r][c] {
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
              set_valid_bit(valid, r)
            }
            _ => has_nulls = true
          }
        }
        let dlen = dict_vals.length()
        let mut already_sorted = true
        for i in 1..<dlen {
          if dict_vals[i].lexical_compare(dict_vals[i - 1]) < 0 {
            already_sorted = false
            break
          }
        }
        if already_sorted {
          cols.push(
            StrCol(
              data=empty_str_arr,
              dict_ids~,
              dict_vals~,
              dict_lookup~,
              valid~,
              has_nulls~,
            ),
          )
        } else {
          let sorted_order : Array[Int32] = Array::make(dlen, 0)
          for i in 0..<dlen {
            sorted_order[i] = i
          }
          sorted_order.sort_by((a, b) => {
            dict_vals[a].lexical_compare(dict_vals[b])
          })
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
          for r in 0..<n {
            let oid = dict_ids[r]
            if oid >= 0 {
              dict_ids[r] = old_to_new[oid]
            }
          }
          cols.push(
            StrCol(
              data=empty_str_arr,
              dict_ids~,
              dict_vals=sorted_vals,
              dict_lookup=sorted_lookup,
              valid~,
              has_nulls~,
            ),
          )
        }
      }
    }
  }
  { len: n, cols, }
}

///|
fn lower_bound_int_col(
  data : FixedArray[Int32],
  lo_init : Int32,
  hi_init : Int32,
  bound : Int32,
  inclusive : Bool,
) -> Int32 {
  if inclusive {
    @verified.lower_bound_verified(data, lo_init, hi_init, bound)
  } else {
    @verified.upper_bound_verified(data, lo_init, hi_init, bound)
  }
}

///|
fn upper_bound_int_col(
  data : FixedArray[Int32],
  lo_init : Int32,
  hi_init : Int32,
  bound : Int32,
  inclusive : Bool,
) -> Int32 {
  if inclusive {
    @verified.upper_bound_verified(data, lo_init, hi_init, bound)
  } else {
    @verified.lower_bound_verified(data, lo_init, hi_init, bound)
  }
}

///|
fn compute_col_scan_bounds(
  tbl : @types.Table,
  ct : @types.ColTable,
  scan_range : @plan.ClusteredScanRange?,
) -> (Int32, Int32) {
  match scan_range {
    Some(sr) => {
      if sr.base_col < 0 ||
        sr.base_col >= ct.sorted_asc.length() ||
        !ct.sorted_asc[sr.base_col] {
        return (0, ct.nrows)
      }
      match ct.cols[sr.base_col] {
        IntCol(data~, ..) => {
          let mut s = 0
          let mut e = ct.nrows
          match sr.lo {
            Some((Int(lv), inc)) => s = lower_bound_int_col(data, s, e, lv, inc)
            Some((lv, inc)) =>
              s = lower_bound_rows(tbl.rows, s, e, sr.base_col, lv, inc)
            None => ()
          }
          match sr.hi {
            Some((Int(hv), inc)) => e = upper_bound_int_col(data, s, e, hv, inc)
            Some((hv, inc)) =>
              e = upper_bound_rows(tbl.rows, s, e, sr.base_col, hv, inc)
            None => ()
          }
          (s, e)
        }
        _ => compute_scan_bounds(tbl, scan_range)
      }
    }
    None => (0, ct.nrows)
  }
}

///|
/// Compiled zero-boxing predicate over projected `ColVec` slots for 64-row SWAR loops.
priv enum FastColPred {
  IntCmpConst(slot~ : Int32, op~ : @sql.BinOp, rhs~ : Int32)
  FloatCmpConst(slot~ : Int32, op~ : @sql.BinOp, rhs~ : Double)
  StrEqDict(slot~ : Int32, dict_id~ : Int32)
  StrNeDict(slot~ : Int32, dict_id~ : Int32)
  AlwaysFalse
  IntCmpCol(lslot~ : Int32, op~ : @sql.BinOp, rslot~ : Int32)
  ColIsNull(slot~ : Int32)
  ColIsNotNull(slot~ : Int32)
  InSet(slot~ : Int32, set~ : InSetRepr, has_unknown~ : Bool, negated~ : Bool)
  Fallback(@plan.PExpr)
}

///|
fn flip_bin_op_col(op : @sql.BinOp) -> @sql.BinOp {
  match op {
    Lt => Gt
    Le => Ge
    Gt => Lt
    Ge => Le
    _ => op
  }
}

///|
fn compile_fast_col_pred(
  expr : @plan.PExpr,
  proj_cols : Array[@types.ColVec],
  col_types~ : Array[@types.DataType]? = None,
) -> FastColPred {
  match expr {
    PUnary(op=IsNull, PSlot(s)) => ColIsNull(slot=s)
    PUnary(op=IsNotNull, PSlot(s)) => ColIsNotNull(slot=s)
    PBinary(op=Eq | Ne | Lt | Le | Gt | Ge as op, PSlot(s), PLit(v)) =>
      compile_slot_lit_pred(s, op, v, proj_cols, expr)
    PBinary(op=Eq | Ne | Lt | Le | Gt | Ge as op, PLit(v), PSlot(s)) =>
      compile_slot_lit_pred(s, flip_bin_op_col(op), v, proj_cols, expr)
    PBinary(op=Eq | Ne | Lt | Le | Gt | Ge as op, PSlot(s1), PSlot(s2)) =>
      match (proj_cols[s1], proj_cols[s2]) {
        (IntCol(..), IntCol(..)) => IntCmpCol(lslot=s1, op~, rslot=s2)
        _ => Fallback(expr)
      }
    PInList(expr=PSlot(s), negated~, list~) if s >= 0 &&
      s < proj_cols.length() &&
      list.length() >= @plan.inlist_hash_threshold =>
      match col_types {
        Some(ctypes) if s < ctypes.length() =>
          match @plan.inlist_literal_values(list) {
            Some(values) =>
              match build_in_set_repr_for_col(ctypes[s], proj_cols[s], values) {
                Some((set, has_unknown)) =>
                  InSet(slot=s, set~, has_unknown~, negated~)
                None => Fallback(expr)
              }
            None => Fallback(expr)
          }
        _ => Fallback(expr)
      }
    _ => Fallback(expr)
  }
}

///|
fn compile_slot_lit_pred(
  slot : Int32,
  op : @sql.BinOp,
  val : @types.Value,
  proj_cols : Array[@types.ColVec],
  orig : @plan.PExpr,
) -> FastColPred {
  if val is Null {
    return AlwaysFalse
  }
  match (proj_cols[slot], val) {
    (IntCol(..), Int(rhs)) => IntCmpConst(slot~, op~, rhs~)
    (FloatCol(..), Float(rhs)) => FloatCmpConst(slot~, op~, rhs~)
    (FloatCol(..), Int(rhs)) => FloatCmpConst(slot~, op~, rhs=rhs.to_double())
    (StrCol(dict_lookup~, ..), Str(s)) if op == Eq || op == Ne =>
      match dict_lookup.get(s) {
        Some(did) =>
          if op == Eq {
            StrEqDict(slot~, dict_id=did)
          } else {
            StrNeDict(slot~, dict_id=did)
          }
        None =>
          if op == Eq {
            AlwaysFalse
          } else {
            // `col <> 'UNSEEN'` is true iff `col IS NOT NULL`!
            ColIsNotNull(slot~)
          }
      }
    _ => Fallback(orig)
  }
}

///|
fn eval_int_cmp(op : @sql.BinOp, a : Int32, b : Int32) -> Bool {
  match op {
    Eq => a == b
    Ne => a != b
    Lt => a < b
    Le => a <= b
    Gt => a > b
    Ge => a >= b
    _ => false
  }
}

///|
fn eval_float_cmp(op : @sql.BinOp, a : Double, b : Double) -> Bool {
  match op {
    Eq => a == b
    Ne => a != b
    Lt => a < b
    Le => a <= b
    Gt => a > b
    Ge => a >= b
    _ => false
  }
}

///|
fn next_pow2_cap(min_entries : Int32) -> Int32 {
  let target = if min_entries < 8 { 16 } else { min_entries * 2 }
  let mut cap = 16
  while cap < target {
    cap = cap << 1
  }
  cap
}

///|
fn hash_i32_fast(k : Int32) -> Int32 {
  let u = k.reinterpret_as_uint()
  ((u ^ (u >> 16)) * 0x85ebca6bU).reinterpret_as_int()
}

///|
fn cmp_col_cells(
  col : @types.ColVec,
  ia : Int32,
  ib : Int32,
  asc : Bool,
) -> Int32 {
  let va_ok = col.is_valid(ia)
  let vb_ok = col.is_valid(ib)
  if !va_ok && !vb_ok {
    return 0
  }
  if !va_ok {
    return if asc { 1 } else { -1 }
  }
  if !vb_ok {
    return if asc { -1 } else { 1 }
  }
  let raw = match col {
    IntCol(data~, ..) => {
      let a = data[ia]
      let b = data[ib]
      if a < b {
        -1
      } else if a > b {
        1
      } else {
        0
      }
    }
    FloatCol(data~, ..) => {
      let a = data[ia]
      let b = data[ib]
      if a < b {
        -1
      } else if a > b {
        1
      } else if a == b {
        0
      } else if a.is_nan() && b.is_nan() {
        0
      } else if a.is_nan() {
        1
      } else {
        -1
      }
    }
    StrCol(..) => col.get_str_at(ia).lexical_compare(col.get_str_at(ib))
    BoolCol(data~, ..) => {
      let a = data[ia]
      let b = data[ib]
      if a == b {
        0
      } else if !a && b {
        -1
      } else {
        1
      }
    }
  }
  if asc {
    raw
  } else {
    -raw
  }
}

///|
/// Execute a columnar `PhysicalPlan` (`O5_Vectorized`) by delegating to the unified
/// columnar engine with ZoneMap/CSR skipping and late materialization disabled
/// (eager `ColBatch` execution).
pub fn execute_columnar_physical(
  plan : @plan.PhysicalPlan,
  out_names : Array[String],
  catalog : @types.Catalog,
) -> @types.QueryResult raise @types.SqlOptError {
  execute_latemat_physical_cfg(plan, out_names, catalog, {
    zonemap_csr: false,
    late_mat: false,
  })
}
