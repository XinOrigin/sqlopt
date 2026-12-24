///|
/// Round 9 (`O8_CompiledPipeline`): Flat Compiled Pipeline Prototype
/// - Compiles bound `HLinearStep` / `HBoundPred` into `#valtype` flat arrays.
/// - Executes a specialized recursive pipeline without per-row boxed-enum dispatch
///   or per-row `Array[HBoundPred]` iteration.
/// - Falls back to the `O7_HolisticFusion` interpreter for unsupported shapes.

///|
#valtype
priv struct CPred {
  tag : Int32
  data_i : FixedArray[Int32]
  data_f : FixedArray[Double]
  valid : FixedArray[UInt64]
  has_nulls : Bool
  op : Int32
  rhs_i : Int32
  rhs_f : Double
  rhs_did : Int32
  is_lt : Bool
  ldata : FixedArray[Int32]
  rdata : FixedArray[Int32]
  lvalid : FixedArray[UInt64]
  rvalid : FixedArray[UInt64]
  lnulls : Bool
  rnulls : Bool
}

///|
fn empty_cpred() -> CPred {
  {
    tag: 0,
    data_i: [],
    data_f: [],
    valid: [],
    has_nulls: false,
    op: 0,
    rhs_i: 0,
    rhs_f: 0.0,
    rhs_did: 0,
    is_lt: false,
    ldata: [],
    rdata: [],
    lvalid: [],
    rvalid: [],
    lnulls: false,
    rnulls: false,
  }
}

///|
fn o8_binop_code(op : @sql.BinOp) -> Int32 {
  match op {
    Eq => 0
    Ne => 1
    Lt => 2
    Le => 3
    Gt => 4
    Ge => 5
    _ => 6
  }
}

///|
fn o8_int_cmp(op : Int32, a : Int32, b : Int32) -> Bool {
  if op == 0 {
    a == b
  } else if op == 1 {
    a != b
  } else if op == 2 {
    a < b
  } else if op == 3 {
    a <= b
  } else if op == 4 {
    a > b
  } else if op == 5 {
    a >= b
  } else {
    false
  }
}

///|
fn o8_float_cmp(op : Int32, a : Double, b : Double) -> Bool {
  if op == 0 {
    a == b
  } else if op == 1 {
    a != b
  } else if op == 2 {
    a < b
  } else if op == 3 {
    a <= b
  } else if op == 4 {
    a > b
  } else if op == 5 {
    a >= b
  } else {
    false
  }
}

///|
fn bind_cpred(bp : HBoundPred) -> CPred? {
  match bp {
    BPAlwaysFalse => Some({ ..empty_cpred(), tag: 0, })
    BPIntConst(data~, valid~, has_nulls~, op~, rhs~, ..) =>
      Some({
        ..empty_cpred(),
        tag: 1,
        data_i: data,
        valid,
        has_nulls,
        op: o8_binop_code(op),
        rhs_i: rhs,
      })
    BPFloatConst(data~, valid~, has_nulls~, op~, rhs~, ..) =>
      Some({
        ..empty_cpred(),
        tag: 2,
        data_f: data,
        valid,
        has_nulls,
        op: o8_binop_code(op),
        rhs_f: rhs,
      })
    BPStrEq(dict_ids~, valid~, has_nulls~, dict_id~, ..) =>
      Some({
        ..empty_cpred(),
        tag: 3,
        data_i: dict_ids,
        valid,
        has_nulls,
        rhs_did: dict_id,
      })
    BPStrNe(dict_ids~, valid~, has_nulls~, dict_id~, ..) =>
      Some({
        ..empty_cpred(),
        tag: 4,
        data_i: dict_ids,
        valid,
        has_nulls,
        rhs_did: dict_id,
      })
    BPStrCmp(dict_ids~, valid~, has_nulls~, is_lt~, threshold_did~, ..) =>
      Some({
        ..empty_cpred(),
        tag: 5,
        data_i: dict_ids,
        valid,
        has_nulls,
        is_lt,
        rhs_did: threshold_did,
      })
    BPIntColCmp(ldata~, lvalid~, lnulls~, rdata~, rvalid~, rnulls~, op~) =>
      Some({
        ..empty_cpred(),
        tag: 6,
        ldata,
        rdata,
        lvalid,
        rvalid,
        lnulls,
        rnulls,
        op: o8_binop_code(op),
      })
    BPColIsNull(valid~, has_nulls~) =>
      Some({ ..empty_cpred(), tag: 7, valid, has_nulls, })
    BPColIsNotNull(valid~, has_nulls~) =>
      Some({ ..empty_cpred(), tag: 8, valid, has_nulls, })
    BPInSet(..) => None
    BPFallback(..) => None
  }
}

///|
fn build_cpreds(leaves : Array[HLeafBound]) -> FixedArray[FixedArray[CPred]]? {
  let n = leaves.length()
  let out = FixedArray::make(n, ([] : FixedArray[CPred]))
  for i in 0..<n {
    let preds = leaves[i].preds
    let np = preds.length()
    if np == 0 || leaf_pred_fast(leaves[i]).ptag != 4 {
      out[i] = []
    } else {
      let ps = FixedArray::make(np, empty_cpred())
      for j in 0..<np {
        match bind_cpred(preds[j]) {
          Some(cp) => ps[j] = cp
          None => return None
        }
      }
      out[i] = ps
    }
  }
  Some(out)
}

///|
fn eval_cpreds(ps : FixedArray[CPred], r : Int32) -> Bool {
  let np = ps.length()
  for i in 0..<np {
    let t = ps.unsafe_get(i).tag
    if t == 0 {
      return false
    } else if t == 1 {
      if (
          ps.unsafe_get(i).has_nulls &&
          !@types.bitmap_is_valid(ps.unsafe_get(i).valid, r)
        ) ||
        !o8_int_cmp(
          ps.unsafe_get(i).op,
          ps.unsafe_get(i).data_i.unsafe_get(r),
          ps.unsafe_get(i).rhs_i,
        ) {
        return false
      }
    } else if t == 2 {
      if (
          ps.unsafe_get(i).has_nulls &&
          !@types.bitmap_is_valid(ps.unsafe_get(i).valid, r)
        ) ||
        !o8_float_cmp(
          ps.unsafe_get(i).op,
          ps.unsafe_get(i).data_f.unsafe_get(r),
          ps.unsafe_get(i).rhs_f,
        ) {
        return false
      }
    } else if t == 3 {
      if (
          ps.unsafe_get(i).has_nulls &&
          !@types.bitmap_is_valid(ps.unsafe_get(i).valid, r)
        ) ||
        ps.unsafe_get(i).data_i.unsafe_get(r) != ps.unsafe_get(i).rhs_did {
        return false
      }
    } else if t == 4 {
      if (
          ps.unsafe_get(i).has_nulls &&
          !@types.bitmap_is_valid(ps.unsafe_get(i).valid, r)
        ) ||
        ps.unsafe_get(i).data_i.unsafe_get(r) == ps.unsafe_get(i).rhs_did {
        return false
      }
    } else if t == 5 {
      if ps.unsafe_get(i).has_nulls &&
        !@types.bitmap_is_valid(ps.unsafe_get(i).valid, r) {
        return false
      }
      let d = ps.unsafe_get(i).data_i.unsafe_get(r)
      let in_range = @verified.like_prefix_range_check(
        0,
        ps.unsafe_get(i).rhs_did,
        d,
      )
      if ps.unsafe_get(i).is_lt {
        if !in_range {
          return false
        }
      } else if in_range {
        return false
      }
    } else if t == 6 {
      if (
          ps.unsafe_get(i).lnulls &&
          !@types.bitmap_is_valid(ps.unsafe_get(i).lvalid, r)
        ) ||
        (
          ps.unsafe_get(i).rnulls &&
          !@types.bitmap_is_valid(ps.unsafe_get(i).rvalid, r)
        ) ||
        !o8_int_cmp(
          ps.unsafe_get(i).op,
          ps.unsafe_get(i).ldata.unsafe_get(r),
          ps.unsafe_get(i).rdata.unsafe_get(r),
        ) {
        return false
      }
    } else if t == 7 {
      if !ps.unsafe_get(i).has_nulls ||
        @types.bitmap_is_valid(ps.unsafe_get(i).valid, r) {
        return false
      }
    } else if t == 8 {
      if ps.unsafe_get(i).has_nulls &&
        !@types.bitmap_is_valid(ps.unsafe_get(i).valid, r) {
        return false
      }
    }
  }
  true
}

///|
#valtype
priv struct CStep {
  kind : Int32
  key_leaf : Int32
  key_data : FixedArray[Int32]
  key_valid : FixedArray[UInt64]
  key_nulls : Bool
  leaf_id : Int32
  min_k : Int32
  max_k : Int32
  base_k : Int32
  is_dense : Bool
  is_safe : Bool
  arr : FixedArray[Int32]
  kbits : FixedArray[UInt64]
  is_anti : Bool
  has_any : Bool
  s0 : Int32
  e0 : Int32
  nrows : Int32
  ptag : Int32
  p_sdid : Int32
  p_idata : FixedArray[Int32]
  p_iop : Int32
  p_irhs : Int32
  p_fdata : FixedArray[Double]
  p_fop : Int32
  p_frhs : Double
  p_sdids : FixedArray[Int32]
  col_cmp : Bool
  c_ldata : FixedArray[Int32]
  c_rdata : FixedArray[Int32]
  c_op : Int32
  row_ids : FixedArray[Int32]
}

///|
fn empty_cstep() -> CStep {
  {
    kind: 0,
    key_leaf: 0,
    key_data: [],
    key_valid: [],
    key_nulls: false,
    leaf_id: 0,
    min_k: 0,
    max_k: 0,
    base_k: 0,
    is_dense: false,
    is_safe: false,
    arr: [],
    kbits: [],
    is_anti: false,
    has_any: false,
    s0: 0,
    e0: 0,
    nrows: 0,
    ptag: 0,
    p_sdid: 0,
    p_idata: [],
    p_iop: 0,
    p_irhs: 0,
    p_fdata: [],
    p_fop: 0,
    p_frhs: 0.0,
    p_sdids: [],
    col_cmp: false,
    c_ldata: [],
    c_rdata: [],
    c_op: 0,
    row_ids: [],
  }
}

///|
priv struct CLeafPredFast {
  ptag : Int32
  sdid : Int32
  idata : FixedArray[Int32]
  iop : Int32
  irhs : Int32
  fdata : FixedArray[Double]
  fop : Int32
  frhs : Double
  sdids : FixedArray[Int32]
}

///|
fn leaf_pred_fast(leaf : HLeafBound) -> CLeafPredFast {
  let np = leaf.preds.length()
  if np == 0 {
    {
      ptag: 0,
      sdid: 0,
      idata: [],
      iop: 0,
      irhs: 0,
      fdata: [],
      fop: 0,
      frhs: 0.0,
      sdids: [],
    }
  } else if np == 1 {
    match leaf.preds[0] {
      BPStrEq(dict_ids~, has_nulls=false, dict_id~, ..) =>
        {
          ptag: 1,
          sdid: dict_id,
          idata: [],
          iop: 0,
          irhs: 0,
          fdata: [],
          fop: 0,
          frhs: 0.0,
          sdids: dict_ids,
        }
      BPIntConst(data~, has_nulls=false, op~, rhs~, ..) =>
        {
          ptag: 2,
          sdid: 0,
          idata: data,
          iop: o8_binop_code(op),
          irhs: rhs,
          fdata: [],
          fop: 0,
          frhs: 0.0,
          sdids: [],
        }
      BPFloatConst(data~, has_nulls=false, op~, rhs~, ..) =>
        {
          ptag: 3,
          sdid: 0,
          idata: [],
          iop: 0,
          irhs: 0,
          fdata: data,
          fop: o8_binop_code(op),
          frhs: rhs,
          sdids: [],
        }
      _ =>
        {
          ptag: 4,
          sdid: 0,
          idata: [],
          iop: 0,
          irhs: 0,
          fdata: [],
          fop: 0,
          frhs: 0.0,
          sdids: [],
        }
    }
  } else {
    {
      ptag: 4,
      sdid: 0,
      idata: [],
      iop: 0,
      irhs: 0,
      fdata: [],
      fop: 0,
      frhs: 0.0,
      sdids: [],
    }
  }
}

///|
fn compile_csteps(steps : Array[HLinearStep]) -> FixedArray[CStep]? {
  let n = steps.length()
  if n <= 0 || n > 7 {
    return None
  }
  let dummy = empty_cstep()
  let out = FixedArray::make(n, dummy)
  for j in 0..<n {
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
        let pf = leaf_pred_fast(pk_leaf)
        out[j] = {
          ..dummy,
          kind: 0,
          key_leaf,
          key_data,
          key_valid,
          key_nulls,
          leaf_id: pk_leaf.leaf_id,
          min_k: min_key,
          max_k: max_key,
          base_k: min_key,
          is_dense: is_dense_id,
          is_safe: min_key >= -1000000000 && max_key <= 1000000000,
          arr: row_of_key,
          s0: pk_leaf.s0,
          e0: pk_leaf.e0,
          nrows: pk_leaf.ct.nrows,
          ptag: pf.ptag,
          p_sdid: pf.sdid,
          p_idata: pf.idata,
          p_iop: pf.iop,
          p_irhs: pf.irhs,
          p_fdata: pf.fdata,
          p_fop: pf.fop,
          p_frhs: pf.frhs,
          p_sdids: pf.sdids,
        }
      }
      LProbeUnclusteredCSR(
        is_left_join=false,
        key_leaf~,
        key_data~,
        key_valid~,
        key_nulls~,
        u_leaf~,
        ucsr~,
        ..
      ) => {
        let pf = leaf_pred_fast(u_leaf)
        out[j] = {
          ..dummy,
          kind: 1,
          key_leaf,
          key_data,
          key_valid,
          key_nulls,
          leaf_id: u_leaf.leaf_id,
          min_k: ucsr.min_key,
          max_k: ucsr.max_key,
          arr: ucsr.offsets,
          row_ids: ucsr.row_ids,
          s0: u_leaf.s0,
          e0: u_leaf.e0,
          ptag: pf.ptag,
          p_sdid: pf.sdid,
          p_idata: pf.idata,
          p_iop: pf.iop,
          p_irhs: pf.irhs,
          p_fdata: pf.fdata,
          p_fop: pf.fop,
          p_frhs: pf.frhs,
          p_sdids: pf.sdids,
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
      ) => {
        let pf = leaf_pred_fast(csr_leaf)
        out[j] = {
          ..dummy,
          kind: 2,
          key_leaf,
          key_data,
          key_valid,
          key_nulls,
          leaf_id: csr_leaf.leaf_id,
          min_k: csr.min_key,
          max_k: csr.max_key,
          base_k: csr.col_idx,
          arr: csr.offsets,
          s0: csr_leaf.s0,
          e0: csr_leaf.e0,
          nrows: csr_leaf.ct.nrows,
          ptag: pf.ptag,
          p_sdid: pf.sdid,
          p_idata: pf.idata,
          p_iop: pf.iop,
          p_irhs: pf.irhs,
          p_fdata: pf.fdata,
          p_fop: pf.fop,
          p_frhs: pf.frhs,
          p_sdids: pf.sdids,
        }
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
        let pf = leaf_pred_fast(csr_leaf)
        let (cc, cld, crd, cop) : (
          Bool,
          FixedArray[Int32],
          FixedArray[Int32],
          Int32,
        ) = match col_cmp {
          Some((ld, op, rd)) => (true, ld, rd, o8_binop_code(op))
          None => (false, [], [], 0)
        }
        out[j] = {
          ..dummy,
          kind: 3,
          key_leaf,
          key_data,
          key_valid,
          key_nulls,
          leaf_id: csr_leaf.leaf_id,
          min_k: csr.min_key,
          max_k: csr.max_key,
          arr: csr.offsets,
          is_anti,
          s0: csr_leaf.s0,
          e0: csr_leaf.e0,
          nrows: csr_leaf.ct.nrows,
          ptag: pf.ptag,
          p_sdid: pf.sdid,
          p_idata: pf.idata,
          p_iop: pf.iop,
          p_irhs: pf.irhs,
          p_fdata: pf.fdata,
          p_fop: pf.fop,
          p_frhs: pf.frhs,
          p_sdids: pf.sdids,
          col_cmp: cc,
          c_ldata: cld,
          c_rdata: crd,
          c_op: cop,
        }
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
      ) =>
        out[j] = {
          ..dummy,
          kind: 4,
          key_leaf,
          key_data,
          key_valid,
          key_nulls,
          min_k: min_key,
          max_k: max_key,
          arr: offsets,
          is_anti,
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
        let pf = leaf_pred_fast(u_leaf)
        let (cc, cld, crd, cop) : (
          Bool,
          FixedArray[Int32],
          FixedArray[Int32],
          Int32,
        ) = match col_cmp {
          Some((ld, op, rd)) => (true, ld, rd, o8_binop_code(op))
          None => (false, [], [], 0)
        }
        out[j] = {
          ..dummy,
          kind: 5,
          key_leaf,
          key_data,
          key_valid,
          key_nulls,
          leaf_id: u_leaf.leaf_id,
          min_k: ucsr.min_key,
          max_k: ucsr.max_key,
          arr: ucsr.offsets,
          row_ids: ucsr.row_ids,
          is_anti,
          s0: u_leaf.s0,
          e0: u_leaf.e0,
          ptag: pf.ptag,
          p_sdid: pf.sdid,
          p_idata: pf.idata,
          p_iop: pf.iop,
          p_irhs: pf.irhs,
          p_fdata: pf.fdata,
          p_fop: pf.fop,
          p_frhs: pf.frhs,
          p_sdids: pf.sdids,
          col_cmp: cc,
          c_ldata: cld,
          c_rdata: crd,
          c_op: cop,
        }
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
        out[j] = {
          ..dummy,
          kind: 6,
          key_leaf,
          key_data,
          key_valid,
          key_nulls,
          base_k,
          min_k,
          max_k,
          is_anti,
          has_any,
          kbits,
        }
      _ => return None
    }
  }
  Some(out)
}

///|
priv struct CExecCtx {
  csteps : FixedArray[CStep]
  cpreds : FixedArray[FixedArray[CPred]]
  cur_rows : FixedArray[Int32]
  sink : HolisticAggSink
  nsteps : Int32
  mut logical_probes : Int32
  mut hash_probes : Int32
  touched : FixedArray[Int32]
  hoist_csr : Bool
  tc_kl : Int32
  tc_kd : FixedArray[Int32]
  tc_kv : FixedArray[UInt64]
  tc_kn : Bool
  tc_lid : Int32
  tc_min_u : UInt32
  tc_span_u : UInt32
  tc_off : FixedArray[Int32]
  tc_s0 : Int32
  tc_e0 : Int32
  tc_ptag : Int32
  tc_idata : FixedArray[Int32]
  tc_iop : Int32
  tc_irhs : Int32
  tc_dead : Bool
  tc_bilinear : (FixedArray[Double], Double, Double, FixedArray[Double])?
  tc_cnt_fsum : FixedArray[Double]?
  dd_pair : (Int32, FixedArray[Int32])?
}

///|
fn CExecCtx::step_pred_ok(self : CExecCtx, si : Int32, r : Int32) -> Bool {
  let pt = self.csteps.unsafe_get(si).ptag
  if pt == 0 {
    true
  } else if pt == 1 {
    self.csteps.unsafe_get(si).p_sdids.unsafe_get(r) ==
    self.csteps.unsafe_get(si).p_sdid
  } else if pt == 2 {
    o8_int_cmp(
      self.csteps.unsafe_get(si).p_iop,
      self.csteps.unsafe_get(si).p_idata.unsafe_get(r),
      self.csteps.unsafe_get(si).p_irhs,
    )
  } else if pt == 3 {
    o8_float_cmp(
      self.csteps.unsafe_get(si).p_fop,
      self.csteps.unsafe_get(si).p_fdata.unsafe_get(r),
      self.csteps.unsafe_get(si).p_frhs,
    )
  } else {
    eval_cpreds(self.cpreds.unsafe_get(self.csteps.unsafe_get(si).leaf_id), r)
  }
}

///|
fn CExecCtx::emit_hoisted_csr(self : CExecCtx) -> Unit {
  let kr = self.cur_rows.unsafe_get(self.tc_kl)
  if kr < 0 || (self.tc_kn && !@types.bitmap_is_valid(self.tc_kv, kr)) {
    return
  }
  let d_u = self.tc_kd.unsafe_get(kr).reinterpret_as_uint() - self.tc_min_u
  if d_u > self.tc_span_u {
    return
  }
  self.logical_probes += 1
  let kd = d_u.reinterpret_as_int()
  let mut r_lo = self.tc_off.unsafe_get(kd)
  let mut r_hi = self.tc_off.unsafe_get(kd + 1)
  if r_lo < self.tc_s0 {
    r_lo = self.tc_s0
  }
  if r_hi > self.tc_e0 {
    r_hi = self.tc_e0
  }
  if r_lo >= r_hi {
    return
  }
  self.touched[self.nsteps - 1] += 1
  if self.tc_ptag == 0 {
    self.cur_rows[self.tc_lid] = r_lo
    let gid = match self.dd_pair {
      Some((gl, gdi)) => gdi[self.cur_rows.unsafe_get(gl)]
      None => self.sink.resolve_gid(self.cur_rows)
    }
    if gid < 0 {
      return
    }
    if self.tc_dead {
      self.sink.add_mult_at_gid(gid, r_hi - r_lo, self.cur_rows)
    } else {
      match self.tc_bilinear {
        Some((adata, c0, c1, bdata)) => {
          let mut acc = 0.0
          for r in r_lo..<r_hi {
            acc += adata[r] * (c0 + c1 * bdata[r])
          }
          self.sink.sum0[gid] += acc
          self.sink.cnt0[gid] += r_hi - r_lo
        }
        None =>
          match self.tc_cnt_fsum {
            Some(fdata) => {
              let mut acc = 0.0
              for r in r_lo..<r_hi {
                acc += fdata[r]
              }
              let rc = r_hi - r_lo
              self.sink.cnt0[gid] += rc
              self.sink.sum1[gid] += acc
              self.sink.cnt1[gid] += rc
            }
            None => {
              self.sink.update_aggs_at_gid(gid, self.cur_rows)
              for r in (r_lo + 1)..<r_hi {
                self.cur_rows[self.tc_lid] = r
                self.sink.update_aggs_at_gid(gid, self.cur_rows)
              }
            }
          }
      }
    }
  } else {
    match self.tc_bilinear {
      Some((adata, c0, c1, bdata)) => {
        let mut acc = 0.0
        let mut mc = 0
        for r in r_lo..<r_hi {
          if o8_int_cmp(self.tc_iop, self.tc_idata.unsafe_get(r), self.tc_irhs) {
            acc += adata[r] * (c0 + c1 * bdata[r])
            mc += 1
          }
        }
        if mc > 0 {
          self.cur_rows[self.tc_lid] = r_lo
          let gid = match self.dd_pair {
            Some((gl, gdi)) => gdi[self.cur_rows.unsafe_get(gl)]
            None => self.sink.resolve_gid(self.cur_rows)
          }
          if gid >= 0 {
            self.sink.sum0[gid] += acc
            self.sink.cnt0[gid] += mc
          }
        }
      }
      None => {
        let mut gid = -1
        for r in r_lo..<r_hi {
          if o8_int_cmp(self.tc_iop, self.tc_idata.unsafe_get(r), self.tc_irhs) {
            self.cur_rows[self.tc_lid] = r
            if gid < 0 {
              gid = match self.dd_pair {
                Some((gl, gdi)) => gdi[self.cur_rows.unsafe_get(gl)]
                None => self.sink.resolve_gid(self.cur_rows)
              }
              if gid < 0 {
                break
              }
            }
            self.sink.update_aggs_at_gid(gid, self.cur_rows)
          }
        }
      }
    }
  }
}

///|
fn CExecCtx::run(self : CExecCtx, si : Int32) -> Unit {
  if self.sink.stopped {
    return
  }
  if self.hoist_csr && si == self.nsteps - 1 {
    self.emit_hoisted_csr()
    return
  }
  if si == self.nsteps {
    match self.dd_pair {
      Some((gl, gdi)) => {
        let gid = gdi.unsafe_get(self.cur_rows.unsafe_get(gl))
        if self.sink.aggs.length() == 1 && self.sink.aggs[0] is HACountStar {
          self.sink.cnt0[gid] += 1
        } else {
          self.sink.update_aggs_at_gid(gid, self.cur_rows)
        }
      }
      None => self.sink.push_tuple(self.cur_rows)
    }
    return
  }
  let k = self.csteps.unsafe_get(si).kind
  if k == 0 {
    self.logical_probes += 1
    let kr = self.cur_rows.unsafe_get(self.csteps.unsafe_get(si).key_leaf)
    if kr < 0 ||
      (
        self.csteps.unsafe_get(si).key_nulls &&
        !@types.bitmap_is_valid(self.csteps.unsafe_get(si).key_valid, kr)
      ) {
      return
    }
    let kv = self.csteps.unsafe_get(si).key_data.unsafe_get(kr)
    if kv < self.csteps.unsafe_get(si).min_k ||
      kv > self.csteps.unsafe_get(si).max_k {
      return
    }
    let pr = if self.csteps.unsafe_get(si).is_dense {
      @verified.dense_pk_row_index_safe(
        kv,
        self.csteps.unsafe_get(si).min_k,
        self.csteps.unsafe_get(si).nrows,
      )
    } else {
      let off = if self.csteps.unsafe_get(si).is_safe {
        @verified.direct_hash_offset_safe(
          kv,
          self.csteps.unsafe_get(si).min_k,
          self.csteps.unsafe_get(si).max_k,
        )
      } else {
        kv - self.csteps.unsafe_get(si).min_k
      }
      self.csteps.unsafe_get(si).arr.unsafe_get(off)
    }
    if !@verified.pk_scan_window_contains(
        pr,
        self.csteps.unsafe_get(si).s0,
        self.csteps.unsafe_get(si).e0,
        self.csteps.unsafe_get(si).nrows,
      ) {
      return
    }
    if !self.step_pred_ok(si, pr) {
      return
    }
    self.cur_rows[self.csteps.unsafe_get(si).leaf_id] = pr
    self.run(si + 1)
  } else if k == 1 {
    let kr = self.cur_rows.unsafe_get(self.csteps.unsafe_get(si).key_leaf)
    if kr < 0 ||
      (
        self.csteps.unsafe_get(si).key_nulls &&
        !@types.bitmap_is_valid(self.csteps.unsafe_get(si).key_valid, kr)
      ) {
      return
    }
    let kv = self.csteps.unsafe_get(si).key_data.unsafe_get(kr)
    let min_u = self.csteps.unsafe_get(si).min_k.reinterpret_as_uint()
    let span_u = self.csteps.unsafe_get(si).max_k.reinterpret_as_uint() - min_u
    let d_u = kv.reinterpret_as_uint() - min_u
    if d_u > span_u {
      return
    }
    self.logical_probes += 1
    self.hash_probes += 1
    let d = d_u.reinterpret_as_int()
    let p_lo = self.csteps.unsafe_get(si).arr.unsafe_get(d)
    let p_hi = self.csteps.unsafe_get(si).arr.unsafe_get(d + 1)
    if p_lo >= p_hi {
      return
    }
    self.touched[si] += 1
    let rids = self.csteps.unsafe_get(si).row_ids
    let us0 = self.csteps.unsafe_get(si).s0
    let ue0 = self.csteps.unsafe_get(si).e0
    let lid = self.csteps.unsafe_get(si).leaf_id
    let pt = self.csteps.unsafe_get(si).ptag
    let mut p = p_lo
    while p < p_hi {
      let ur = rids.unsafe_get(p)
      p += 1
      if ur >= ue0 {
        break
      }
      if ur >= us0 && (pt == 0 || self.step_pred_ok(si, ur)) {
        self.cur_rows[lid] = ur
        self.run(si + 1)
        if self.sink.stopped {
          return
        }
      }
    }
  } else if k == 2 {
    let kr = self.cur_rows.unsafe_get(self.csteps.unsafe_get(si).key_leaf)
    if kr < 0 ||
      (
        self.csteps.unsafe_get(si).key_nulls &&
        !@types.bitmap_is_valid(self.csteps.unsafe_get(si).key_valid, kr)
      ) {
      return
    }
    let kv = self.csteps.unsafe_get(si).key_data.unsafe_get(kr)
    let min_u = self.csteps.unsafe_get(si).min_k.reinterpret_as_uint()
    let span_u = self.csteps.unsafe_get(si).max_k.reinterpret_as_uint() - min_u
    let d_u = kv.reinterpret_as_uint() - min_u
    if d_u > span_u {
      return
    }
    self.logical_probes += 1
    self.hash_probes += 1
    let kd = d_u.reinterpret_as_int()
    let mut r_lo = self.csteps.unsafe_get(si).arr.unsafe_get(kd)
    let mut r_hi = self.csteps.unsafe_get(si).arr.unsafe_get(kd + 1)
    if r_lo < self.csteps.unsafe_get(si).s0 {
      r_lo = self.csteps.unsafe_get(si).s0
    }
    if r_hi > self.csteps.unsafe_get(si).e0 {
      r_hi = self.csteps.unsafe_get(si).e0
    }
    if r_lo >= r_hi {
      return
    }
    self.touched[si] += 1
    let lid = self.csteps.unsafe_get(si).leaf_id
    let pt = self.csteps.unsafe_get(si).ptag
    let mut r = r_lo
    while r < r_hi {
      let cr = r
      r += 1
      if pt == 0 || self.step_pred_ok(si, cr) {
        self.cur_rows[lid] = cr
        self.run(si + 1)
        if self.sink.stopped {
          return
        }
      }
    }
  } else if k == 3 {
    self.logical_probes += 1
    self.hash_probes += 1
    let kr = self.cur_rows.unsafe_get(self.csteps.unsafe_get(si).key_leaf)
    let mut matched = false
    if kr >= 0 &&
      (
        !self.csteps.unsafe_get(si).key_nulls ||
        @types.bitmap_is_valid(self.csteps.unsafe_get(si).key_valid, kr)
      ) {
      let kv = self.csteps.unsafe_get(si).key_data.unsafe_get(kr)
      if kv >= self.csteps.unsafe_get(si).min_k &&
        kv <= self.csteps.unsafe_get(si).max_k {
        let kd = kv - self.csteps.unsafe_get(si).min_k
        let mut r_lo = self.csteps.unsafe_get(si).arr.unsafe_get(kd)
        let mut r_hi = self.csteps.unsafe_get(si).arr.unsafe_get(kd + 1)
        if r_lo < self.csteps.unsafe_get(si).s0 {
          r_lo = self.csteps.unsafe_get(si).s0
        }
        if r_hi > self.csteps.unsafe_get(si).e0 {
          r_hi = self.csteps.unsafe_get(si).e0
        }
        if r_lo <= r_hi &&
          @verified.csr_run_slice_len(
            r_lo,
            r_hi,
            self.csteps.unsafe_get(si).nrows,
          ) >
          0 {
          self.touched[si] += 1
          if self.csteps.unsafe_get(si).col_cmp {
            let mut cr = r_lo
            while cr < r_hi {
              if o8_int_cmp(
                  self.csteps.unsafe_get(si).c_op,
                  self.csteps.unsafe_get(si).c_ldata.unsafe_get(cr),
                  self.csteps.unsafe_get(si).c_rdata.unsafe_get(cr),
                ) {
                matched = true
                break
              }
              cr += 1
            }
          } else if self.csteps.unsafe_get(si).ptag == 0 {
            matched = true
          } else {
            let mut cr = r_lo
            while cr < r_hi {
              if self.step_pred_ok(si, cr) {
                matched = true
                break
              }
              cr += 1
            }
          }
        }
      }
    }
    if matched != self.csteps.unsafe_get(si).is_anti {
      self.run(si + 1)
    }
  } else if k == 4 {
    self.logical_probes += 1
    self.hash_probes += 1
    let kr = self.cur_rows.unsafe_get(self.csteps.unsafe_get(si).key_leaf)
    let mut matched = false
    if kr >= 0 &&
      (
        !self.csteps.unsafe_get(si).key_nulls ||
        @types.bitmap_is_valid(self.csteps.unsafe_get(si).key_valid, kr)
      ) {
      let kv = self.csteps.unsafe_get(si).key_data.unsafe_get(kr)
      if kv >= self.csteps.unsafe_get(si).min_k &&
        kv <= self.csteps.unsafe_get(si).max_k {
        let kd = kv - self.csteps.unsafe_get(si).min_k
        self.touched[si] += 1
        matched = self.csteps.unsafe_get(si).arr.unsafe_get(kd + 1) >
          self.csteps.unsafe_get(si).arr.unsafe_get(kd)
      }
    }
    if matched != self.csteps.unsafe_get(si).is_anti {
      self.run(si + 1)
    }
  } else if k == 5 {
    self.logical_probes += 1
    self.hash_probes += 1
    let kr = self.cur_rows.unsafe_get(self.csteps.unsafe_get(si).key_leaf)
    let mut matched = false
    if kr >= 0 &&
      (
        !self.csteps.unsafe_get(si).key_nulls ||
        @types.bitmap_is_valid(self.csteps.unsafe_get(si).key_valid, kr)
      ) {
      let kv = self.csteps.unsafe_get(si).key_data.unsafe_get(kr)
      if kv >= self.csteps.unsafe_get(si).min_k &&
        kv <= self.csteps.unsafe_get(si).max_k {
        let kd = kv - self.csteps.unsafe_get(si).min_k
        let p_lo = self.csteps.unsafe_get(si).arr.unsafe_get(kd)
        let p_hi = self.csteps.unsafe_get(si).arr.unsafe_get(kd + 1)
        if p_lo < p_hi {
          self.touched[si] += 1
          let rids = self.csteps.unsafe_get(si).row_ids
          let us0 = self.csteps.unsafe_get(si).s0
          let ue0 = self.csteps.unsafe_get(si).e0
          if self.csteps.unsafe_get(si).col_cmp {
            let mut pi = p_lo
            while pi < p_hi {
              let rr = rids.unsafe_get(pi)
              if rr >= us0 &&
                rr < ue0 &&
                o8_int_cmp(
                  self.csteps.unsafe_get(si).c_op,
                  self.csteps.unsafe_get(si).c_ldata.unsafe_get(rr),
                  self.csteps.unsafe_get(si).c_rdata.unsafe_get(rr),
                ) {
                matched = true
                break
              }
              pi += 1
            }
          } else if self.csteps.unsafe_get(si).ptag == 0 {
            let mut pi = p_lo
            while pi < p_hi {
              let rr = rids.unsafe_get(pi)
              if rr >= us0 && rr < ue0 {
                matched = true
                break
              }
              pi += 1
            }
          } else {
            let mut pi = p_lo
            while pi < p_hi {
              let rr = rids.unsafe_get(pi)
              if rr >= us0 && rr < ue0 && self.step_pred_ok(si, rr) {
                matched = true
                break
              }
              pi += 1
            }
          }
        }
      }
    }
    if matched != self.csteps.unsafe_get(si).is_anti {
      self.run(si + 1)
    }
  } else if k == 6 {
    self.logical_probes += 1
    self.hash_probes += 1
    let mut matched = false
    if self.csteps.unsafe_get(si).has_any {
      let kr = self.cur_rows.unsafe_get(self.csteps.unsafe_get(si).key_leaf)
      if kr >= 0 &&
        (
          !self.csteps.unsafe_get(si).key_nulls ||
          @types.bitmap_is_valid(self.csteps.unsafe_get(si).key_valid, kr)
        ) {
        let kv = self.csteps.unsafe_get(si).key_data.unsafe_get(kr)
        if kv >= self.csteps.unsafe_get(si).min_k &&
          kv <= self.csteps.unsafe_get(si).max_k {
          let d = kv - self.csteps.unsafe_get(si).base_k
          if self.csteps.unsafe_get(si).kbits.length() == 1 {
            matched = (
                (self.csteps.unsafe_get(si).kbits.unsafe_get(0) >> (d & 63)) &
                1UL
              ) !=
              0UL
          } else {
            matched = (
                (
                  self.csteps.unsafe_get(si).kbits.unsafe_get(d >> 6) >>
                  (d & 63)
                ) &
                1UL
              ) !=
              0UL
          }
        }
      }
    }
    if matched != self.csteps.unsafe_get(si).is_anti {
      self.run(si + 1)
    }
  }
}

///|
fn exec_compiled_pipeline_into_sink(
  dleaf : HLeafBound,
  kh : HKeyRangeFilter?,
  steps : Array[HLinearStep],
  cpreds : FixedArray[FixedArray[CPred]],
  agg_live_mask : UInt64,
  g_base0 : Int32,
  g_base1 : Int32,
  cur_rows : FixedArray[Int32],
  sink : HolisticAggSink,
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Bool raise @types.SqlOptError {
  let nsteps = steps.length()
  let csteps = match compile_csteps(steps) {
    Some(cs) => cs
    None => return false
  }
  for st in csteps {
    if st.kind == 0 || st.kind == 2 || st.kind == 1 {
      if st.s0 >= st.e0 {
        return true
      }
    }
  }
  let (s0, e0) = tighten_bounds_by_kr(dleaf, kh)
  if s0 >= e0 {
    return true
  }
  let trail_idx = nsteps - 1
  let mut hoist_csr = false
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
  let mut tc_iop = 0
  let mut tc_irhs = 0
  let mut tc_dead = false
  let mut tc_bilinear : (FixedArray[Double], Double, Double, FixedArray[Double])? = None
  let mut tc_cnt_fsum : FixedArray[Double]? = None
  let tst = csteps[trail_idx]
  if tst.kind == 2 &&
    sink.group_hoistable_over_csr(tst.leaf_id, tst.base_k, g_base0, g_base1) &&
    (tst.ptag == 0 || tst.ptag == 2) {
    hoist_csr = true
    tc_kl = tst.key_leaf
    tc_kd = tst.key_data
    tc_kv = tst.key_valid
    tc_kn = tst.key_nulls
    tc_lid = tst.leaf_id
    tc_min_u = tst.min_k.reinterpret_as_uint()
    tc_span_u = tst.max_k.reinterpret_as_uint() - tc_min_u
    tc_off = tst.arr
    tc_s0 = tst.s0
    tc_e0 = tst.e0
    tc_dead = ((agg_live_mask >> tc_lid) & 1UL) == 0UL
    if tst.ptag == 2 {
      tc_ptag = 1
      tc_idata = tst.p_idata
      tc_iop = tst.p_iop
      tc_irhs = tst.p_irhs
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
  let dd_pair : (Int32, FixedArray[Int32])? = match sink.gmode {
    GStrDictDirect(leaf_id=gl, dict_ids=gdi, needs_seen=false, ..) =>
      Some((gl, gdi))
    _ => None
  }
  let ctx : CExecCtx = {
    csteps,
    cpreds,
    cur_rows,
    sink,
    nsteps,
    logical_probes: 0,
    hash_probes: 0,
    touched: FixedArray::make(nsteps, 0),
    hoist_csr,
    tc_kl,
    tc_kd,
    tc_kv,
    tc_kn,
    tc_lid,
    tc_min_u,
    tc_span_u,
    tc_off,
    tc_s0,
    tc_e0,
    tc_ptag,
    tc_idata,
    tc_iop,
    tc_irhs,
    tc_dead,
    tc_bilinear,
    tc_cnt_fsum,
    dd_pair,
  }
  let d_lid = dleaf.leaf_id
  let syns = dleaf.ct.synopses
  let nfp = dleaf.preds.length()
  let mut d_tag = 5
  let mut d_idata : FixedArray[Int32] = []
  let mut d_iop = 0
  let mut d_irhs = 0
  let mut d_iop2 = 0
  let mut d_irhs2 = 0
  let mut d_sdata : FixedArray[Int32] = []
  let mut d_sdid = 0
  let mut d_fdata : FixedArray[Double] = []
  let mut d_fop = 0
  let mut d_frhs = 0.0
  if nfp == 0 {
    d_tag = 0
  } else if nfp == 1 {
    match dleaf.preds[0] {
      BPIntConst(data~, has_nulls=false, op~, rhs~, ..) => {
        d_tag = 1
        d_idata = data
        d_iop = o8_binop_code(op)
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
        d_fop = o8_binop_code(op)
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
        d_iop = o8_binop_code(op1)
        d_irhs = r1
        d_iop2 = o8_binop_code(op2)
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
      if d_tag != 5 && !all_pass {
        let ok = if d_tag == 1 {
          o8_int_cmp(d_iop, d_idata[dr], d_irhs)
        } else if d_tag == 2 {
          d_sdata[dr] == d_sdid
        } else if d_tag == 3 {
          o8_float_cmp(d_fop, d_fdata[dr], d_frhs)
        } else {
          let v = d_idata[dr]
          o8_int_cmp(d_iop, v, d_irhs) && o8_int_cmp(d_iop2, v, d_irhs2)
        }
        if !ok {
          continue
        }
      }
      cur_rows[d_lid] = dr
      if nsteps == 1 && hoist_csr {
        ctx.emit_hoisted_csr()
      } else {
        ctx.run(0)
      }
      if sink.stopped {
        break
      }
    }
    base += 64
  }
  if ctx.hash_probes > 0 {
    stats.hash_probes += @types.valid_word_count(ctx.hash_probes)
  }
  if ctx.logical_probes > 0 {
    stats.logical_hash_probes += ctx.logical_probes
  }
  for j in 0..<nsteps {
    let t = ctx.touched[j]
    if t > 0 {
      stats.rows_scanned += @types.valid_word_count(t)
      stats.logical_rows_scanned += t
    }
  }
  true
}
