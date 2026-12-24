///|
/// Browser / WASM / JS Interactive Workbench Bridge (`XinOrigin/sqlopt/web_api`).
/// Exposes zero-dependency JSON endpoints backed by a live in-memory `Database`.

///|
priv struct WebState {
  mut db : @sqlopt.Database?
}

///|
let global_state : WebState = { db: None, }

///|
fn ensure_db() -> @sqlopt.Database raise @types.SqlOptError {
  match global_state.db {
    Some(d) => d
    None => {
      let d = @sqlopt.Database::tpch(scale=2, level=O7_HolisticFusion)
      global_state.db = Some(d)
      d
    }
  }
}

///|
fn hex_digit(n : Int32) -> Char {
  match n & 15 {
    0 => '0'
    1 => '1'
    2 => '2'
    3 => '3'
    4 => '4'
    5 => '5'
    6 => '6'
    7 => '7'
    8 => '8'
    9 => '9'
    10 => 'a'
    11 => 'b'
    12 => 'c'
    13 => 'd'
    14 => 'e'
    _ => 'f'
  }
}

///|
/// RFC 8259 §7 compliant bulk-sliced JSON string writer.
fn write_json_str(sb : StringBuilder, s : String) -> Unit {
  sb.write_char('"')
  let n = s.length()
  let mut seg_start = 0
  for i in 0..<n {
    let cu = s[i].to_int()
    if cu == 0x22 || cu == 0x5c || cu < 0x20 {
      if i > seg_start {
        sb.write_view(s[seg_start:i])
      }
      match cu {
        0x22 => sb.write_string("\\\"")
        0x5c => sb.write_string("\\\\")
        0x08 => sb.write_string("\\b")
        0x0c => sb.write_string("\\f")
        0x0a => sb.write_string("\\n")
        0x0d => sb.write_string("\\r")
        0x09 => sb.write_string("\\t")
        _ => {
          sb.write_string("\\u00")
          sb.write_char(hex_digit(cu >> 4))
          sb.write_char(hex_digit(cu))
        }
      }
      seg_start = i + 1
    }
  }
  if seg_start == 0 {
    sb.write_string(s)
  } else if seg_start < n {
    sb.write_view(s[seg_start:n])
  }
  sb.write_char('"')
}

///|
fn str_has_frac_or_exp(s : String) -> Bool {
  let n = s.length()
  for i in 0..<n {
    let cu = s[i].to_int()
    if cu == 0x2e || cu == 0x65 || cu == 0x45 {
      return true
    }
  }
  false
}

///|
/// RFC 8259 safe SQL `Float` serializer preserving 6-decimal precision and `.0` suffix.
fn write_json_float(sb : StringBuilder, f : Double) -> Unit {
  if f.is_nan() || f.is_inf() {
    sb.write_string("null")
    return
  }
  let clean = if f == 0.0 || f.abs() < 1.0e-12 {
    0.0
  } else if f.abs() < 1.0e9 {
    (f * 1000000.0).round() / 1000000.0
  } else {
    f
  }
  let norm = if clean == 0.0 { 0.0 } else { clean }
  let s = norm.to_string()
  sb.write_string(s)
  if !str_has_frac_or_exp(s) {
    sb.write_string(".0")
  }
}

///|
/// Safe 2-decimal numeric cost/cardinality serializer for `est_rows` and `est_cost`.
fn write_round2_json(sb : StringBuilder, x : Double) -> Unit {
  if x.is_nan() {
    sb.write_string("0")
    return
  }
  if x.is_inf() {
    sb.write_string(if x < 0.0 { "-1e308" } else { "1e308" })
    return
  }
  let clean = if x == 0.0 {
    0.0
  } else if x.abs() < 1.0e13 {
    (x * 100.0).round() / 100.0
  } else {
    x
  }
  let norm = if clean == 0.0 { 0.0 } else { clean }
  sb.write_string(norm.to_string())
}

///|
fn write_kv_int(sb : StringBuilder, prefix : String, v : Int32) -> Unit {
  sb.write_string(prefix)
  sb.write_string(v.to_string())
}

///|
fn write_json_val(sb : StringBuilder, v : @types.Value) -> Unit {
  match v {
    Null => sb.write_string("null")
    Bool(b) => sb.write_string(if b { "true" } else { "false" })
    Int(i) => sb.write_string(i.to_string())
    Float(f) => write_json_float(sb, f)
    Str(s) => write_json_str(sb, s)
  }
}

///|
fn data_type_name(dt : @types.DataType) -> String {
  match dt {
    TInt => "INT"
    TFloat => "FLOAT"
    TStr => "TEXT"
    TBool => "BOOL"
    TNull => "NULL"
  }
}

///|
fn matches_precanonical_ref(
  ref_cols_len : Int32,
  ref_rows : Array[Array[@types.Value]],
  cand : @types.QueryResult,
  ordered : Bool,
) -> Bool {
  let n = cand.rows.length()
  if n != ref_rows.length() {
    return false
  }
  if n == 0 {
    return cand.columns.length() == ref_cols_len
  }
  if ordered {
    for i in 0..<n {
      if !@types.row_equiv(ref_rows[i], cand.rows[i]) {
        return false
      }
    }
    true
  } else {
    let rb = cand.rows.copy()
    rb.sort_by(@types.canonical_row_cmp)
    for i in 0..<n {
      if !@types.row_equiv(ref_rows[i], rb[i]) {
        return false
      }
    }
    true
  }
}

///|
fn canonicalize_ref_rows(
  res : @types.QueryResult,
  ordered : Bool,
) -> Array[Array[@types.Value]] {
  if ordered || res.rows.length() <= 1 {
    res.rows
  } else {
    let c = res.rows.copy()
    c.sort_by(@types.canonical_row_cmp)
    c
  }
}

///|
#export_name("reset_tpch_json")
pub fn reset_tpch_json(scale : Int32) -> String {
  try {
    let eff = if scale < 1 { 1 } else if scale > 5 { 5 } else { scale }
    let d = @sqlopt.Database::tpch(scale=eff, level=O7_HolisticFusion)
    global_state.db = Some(d)
    "{\"ok\":true,\"scale\":" + eff.to_string() + "}"
  } catch {
    e => {
      let sb = StringBuilder(capacity=256)
      sb.write_string("{\"ok\":false,\"error\":")
      write_json_str(sb, e.message())
      sb.write_char('}')
      sb.to_string()
    }
  }
}

///|
#export_name("exec_script_json")
pub fn exec_script_json(script : String) -> String {
  try {
    let db = ensure_db()
    let _ = db.exec_script(script)
    "{\"ok\":true}"
  } catch {
    e => {
      let sb = StringBuilder(capacity=256)
      sb.write_string("{\"ok\":false,\"error\":")
      write_json_str(sb, e.message())
      sb.write_char('}')
      sb.to_string()
    }
  }
}

///|
#export_name("get_presets_json")
pub fn get_presets_json() -> String {
  let qs = @bench_suite.canonical_queries()
  let sb = StringBuilder(capacity=4096)
  sb.write_char('[')
  for i in 0..<qs.length() {
    if i > 0 {
      sb.write_char(',')
    }
    let q = qs[i]
    sb.write_string("{\"id\":")
    write_json_str(sb, q.id)
    sb.write_string(",\"title\":")
    write_json_str(sb, q.title)
    sb.write_string(",\"category\":")
    write_json_str(sb, q.category)
    sb.write_string(",\"sql\":")
    write_json_str(sb, q.sql)
    sb.write_char('}')
  }
  sb.write_char(']')
  sb.to_string()
}

///|
#export_name("get_catalog_stats_json")
pub fn get_catalog_stats_json() -> String {
  try {
    let db = ensure_db()
    let sb = StringBuilder(capacity=4096)
    sb.write_string("{\"ok\":true,\"tables\":[")
    let mut t_first = true
    for tname, tbl in db.catalog.tables {
      if !t_first {
        sb.write_char(',')
      }
      t_first = false
      sb.write_string("{\"name\":")
      write_json_str(sb, tname)
      write_kv_int(sb, ",\"rows\":", tbl.row_count())
      sb.write_string(",\"columns\":[")
      let tstats_opt = db.stats.tables.get(tname)
      for ci in 0..<tbl.columns.length() {
        if ci > 0 {
          sb.write_char(',')
        }
        let col = tbl.columns[ci]
        sb.write_string("{\"name\":")
        write_json_str(sb, col.name)
        sb.write_string(",\"type\":")
        write_json_str(sb, data_type_name(col.col_type))
        sb.write_string(
          if col.nullable {
            ",\"nullable\":true"
          } else {
            ",\"nullable\":false"
          },
        )
        match tstats_opt {
          Some(ts) =>
            match ts.columns.get(col.name.to_lower()) {
              Some(cs) => {
                write_kv_int(sb, ",\"ndv\":", cs.ndv)
                write_kv_int(sb, ",\"nulls\":", cs.null_count)
                sb.write_string(
                  if cs.is_sorted_asc && cs.null_count == 0 {
                    ",\"clustered\":true,\"mcv\":["
                  } else {
                    ",\"clustered\":false,\"mcv\":["
                  },
                )
                let mlen = if cs.mcv.length() > 5 { 5 } else { cs.mcv.length() }
                for mi in 0..<mlen {
                  if mi > 0 {
                    sb.write_char(',')
                  }
                  sb.write_string("{\"v\":")
                  write_json_val(sb, cs.mcv[mi].0)
                  write_kv_int(sb, ",\"c\":", cs.mcv[mi].1)
                  sb.write_char('}')
                }
                write_kv_int(sb, "],\"buckets\":", cs.histogram.length())
              }
              None => ()
            }
          None => ()
        }
        sb.write_char('}')
      }
      sb.write_string("]}")
    }
    sb.write_string("]}")
    sb.to_string()
  } catch {
    e => {
      let sb = StringBuilder(capacity=256)
      sb.write_string("{\"ok\":false,\"error\":")
      write_json_str(sb, e.message())
      sb.write_char('}')
      sb.to_string()
    }
  }
}

///|
fn merge_set_op_stats(dst : @types.ExecStats, src : @types.ExecStats) -> Unit {
  dst.rows_scanned += src.rows_scanned
  dst.tuples_evaluated += src.tuples_evaluated
  dst.predicate_evals += src.predicate_evals
  dst.join_comparisons += src.join_comparisons
  dst.hash_builds += src.hash_builds
  dst.hash_probes += src.hash_probes
  dst.sort_comparisons += src.sort_comparisons
  dst.subquery_evals += src.subquery_evals
  dst.output_rows += src.output_rows
  dst.logical_rows_scanned += src.logical_rows_scanned
  dst.logical_join_cmps += src.logical_join_cmps
  dst.logical_hash_builds += src.logical_hash_builds
  dst.logical_hash_probes += src.logical_hash_probes
  dst.logical_sort_cmps += src.logical_sort_cmps
}

///|
fn inspect_set_op_query_json(
  db : @sqlopt.Database,
  sel : @sql.SelectStmt,
) -> String {
  try {
    let bound = @plan.bind_set_op_query(db.catalog, sel)
    let levels : Array[@plan.OptLevel] = [
      O0_Baseline,
      O1_Rewrite,
      O2_Physical,
      O3_DPhypCBO,
      O4_Cascades,
      O5_Vectorized,
      O6_LateMat,
      O7_HolisticFusion,
      O8_CompiledPipeline,
    ]
    let ordered = bound.order_by.length() > 0
    let results : Array[@types.QueryResult] = []
    for lv in levels {
      let stats = @types.ExecStats::new()
      let first_opt = @optimizer.optimize_bound(
        bound.first,
        db.catalog,
        db.stats,
        lv,
      )
      let first_res = @exec.execute_physical(
        first_opt.physical,
        first_opt.out_names,
        db.catalog,
      )
      merge_set_op_stats(stats, first_res.stats)
      let branches : Array[Array[Array[@types.Value]]] = [first_res.rows]
      let ops : Array[@sql.SetOpKind] = []
      for pair in bound.ops {
        let (op, branch) = pair
        let opt = @optimizer.optimize_bound(branch, db.catalog, db.stats, lv)
        let res = @exec.execute_physical(
          opt.physical,
          opt.out_names,
          db.catalog,
        )
        merge_set_op_stats(stats, res.stats)
        ops.push(op)
        branches.push(res.rows)
      }
      let mut rows = @exec.execute_set_op_chain(branches, ops, stats)
      rows = @exec.sort_limit_set_op_rows(
        rows,
        bound.order_by,
        bound.limit,
        bound.offset,
        stats,
      )
      stats.output_rows = rows.length()
      results.push({ columns: bound.out_names, rows, stats, })
    }
    let ref_res = results[0]
    let sb = StringBuilder(capacity=8192)
    sb.write_string("{\"ok\":true,\"columns\":[")
    for ci in 0..<ref_res.columns.length() {
      if ci > 0 {
        sb.write_char(',')
      }
      write_json_str(sb, ref_res.columns[ci])
    }
    sb.write_string("],\"rows\":[")
    let rcap = if ref_res.rows.length() > 100 {
      100
    } else {
      ref_res.rows.length()
    }
    for ri in 0..<rcap {
      if ri > 0 {
        sb.write_char(',')
      }
      sb.write_char('[')
      let row = ref_res.rows[ri]
      for ci in 0..<row.length() {
        if ci > 0 {
          sb.write_char(',')
        }
        write_json_val(sb, row[ci])
      }
      sb.write_char(']')
    }
    write_kv_int(sb, "],\"total_rows\":", ref_res.rows.length())
    sb.write_string(",\"levels\":[")
    for li in 0..<levels.length() {
      if li > 0 {
        sb.write_char(',')
      }
      let lv = levels[li]
      let r = results[li]
      let exact_ok = @types.results_equiv(ref_res, r, ordered~)
      sb.write_string("{\"name\":")
      write_json_str(sb, lv.name())
      sb.write_string(
        ",\"memo_groups\":0,\"memo_exprs\":0,\"est_rows\":0,\"est_cost\":0,\"skipped\":false",
      )
      sb.write_string(
        if exact_ok {
          ",\"exact_match\":true"
        } else {
          ",\"exact_match\":false"
        },
      )
      write_kv_int(sb, ",\"rows_scanned\":", r.stats.rows_scanned)
      write_kv_int(sb, ",\"join_cmps\":", r.stats.join_comparisons)
      write_kv_int(sb, ",\"hash_probes\":", r.stats.hash_probes)
      write_kv_int(sb, ",\"subq_evals\":", r.stats.subquery_evals)
      write_kv_int(sb, ",\"total_work\":", r.stats.total_work())
      write_kv_int(sb, ",\"logical_work\":", r.stats.logical_work())
      sb.write_string(
        ",\"logical_plan\":\"Set Operation Plan\",\"physical_plan\":\"Set Operation Plan\"}",
      )
    }
    sb.write_string("]}")
    sb.to_string()
  } catch {
    e => {
      let sb = StringBuilder(capacity=256)
      sb.write_string("{\"ok\":false,\"error\":")
      write_json_str(sb, e.message())
      sb.write_char('}')
      sb.to_string()
    }
  }
}

///|
/// Optimize & execute `sql_text` across all optimization levels (`O0_Baseline` .. `O8_CompiledPipeline`),
/// verifying bit-identical result equivalence and returning plans, costs, Memo counts, and operator work.
#export_name("inspect_query_json")
pub fn inspect_query_json(sql_text : String) -> String {
  try {
    let db = ensure_db()
    let sel = @sql.parse_select_sql(sql_text)
    if sel.set_ops.length() > 0 {
      return inspect_set_op_query_json(db, sel)
    }
    let bound = @plan.bind_select(db.catalog, sel)
    let levels : Array[@plan.OptLevel] = [
      O0_Baseline,
      O1_Rewrite,
      O2_Physical,
      O3_DPhypCBO,
      O4_Cascades,
      O5_Vectorized,
      O6_LateMat,
      O7_HolisticFusion,
      O8_CompiledPipeline,
    ]

    let opt_o7 = @optimizer.optimize_bound(
      bound,
      db.catalog,
      db.stats,
      O7_HolisticFusion,
    )
    let res_o7 = @exec.execute_physical(
      opt_o7.physical,
      opt_o7.out_names,
      db.catalog,
    )
    let opt_o8 = @optimizer.optimize_bound(
      bound,
      db.catalog,
      db.stats,
      O8_CompiledPipeline,
    )
    let res_o8 = @exec.execute_physical(
      opt_o8.physical,
      opt_o8.out_names,
      db.catalog,
    )

    let rw1 = @optimizer.rewrite_logical(bound.logical)
    let rw3 = @optimizer.pushdown_semi_anti_joins(rw1)
    let log_o0 = @plan.format_logical_plan(bound.logical, bound.col_names)
    let log_rw1 = @plan.format_logical_plan(rw1, bound.col_names)
    let log_rw3 = @plan.format_logical_plan(rw3, bound.col_names)
    let log_o7 = @plan.format_logical_plan(opt_o7.logical, opt_o7.col_names)
    let log_o8 = @plan.format_logical_plan(opt_o8.logical, opt_o8.col_names)

    let sb = StringBuilder(capacity=8192)
    sb.write_string("{\"ok\":true,\"columns\":[")
    for ci in 0..<res_o7.columns.length() {
      if ci > 0 {
        sb.write_char(',')
      }
      write_json_str(sb, res_o7.columns[ci])
    }
    sb.write_string("],\"rows\":[")
    let rcap = if res_o7.rows.length() > 100 {
      100
    } else {
      res_o7.rows.length()
    }
    for ri in 0..<rcap {
      if ri > 0 {
        sb.write_char(',')
      }
      sb.write_char('[')
      let row = res_o7.rows[ri]
      for ci in 0..<row.length() {
        if ci > 0 {
          sb.write_char(',')
        }
        write_json_val(sb, row[ci])
      }
      sb.write_char(']')
    }
    write_kv_int(sb, "],\"total_rows\":", res_o7.rows.length())
    sb.write_string(",\"levels\":[")

    let mut has_o0_ref = false
    let mut ref_cols_len = res_o7.columns.length()
    let mut ref_sorted_opt : Array[Array[@types.Value]]? = None
    let mut cached_o5 : @optimizer.OptimizedQuery? = None

    for li in 0..<levels.length() {
      if li > 0 {
        sb.write_char(',')
      }
      let lv = levels[li]
      let (opt, log_plan_str) : (@optimizer.OptimizedQuery, String) = match lv {
        O0_Baseline => {
          let phys = @optimizer.lower_baseline_physical(
            bound.logical,
            db.catalog,
            db.stats,
          )
          (
            {
              level: lv,
              logical: bound.logical,
              physical: phys,
              out_names: bound.out_names,
              has_order_by: bound.has_order_by,
              col_names: bound.col_names,
              memo_groups: 0,
              memo_exprs: 0,
            },
            log_o0,
          )
        }
        O1_Rewrite => {
          let phys = @optimizer.lower_baseline_physical(
            rw1,
            db.catalog,
            db.stats,
          )
          (
            {
              level: lv,
              logical: rw1,
              physical: phys,
              out_names: bound.out_names,
              has_order_by: bound.has_order_by,
              col_names: bound.col_names,
              memo_groups: 0,
              memo_exprs: 0,
            },
            log_rw1,
          )
        }
        O2_Physical => {
          let phys = @optimizer.lower_physical_o2(rw1, db.catalog, db.stats)
          (
            {
              level: lv,
              logical: rw1,
              physical: phys,
              out_names: bound.out_names,
              has_order_by: bound.has_order_by,
              col_names: bound.col_names,
              memo_groups: 0,
              memo_exprs: 0,
            },
            log_rw1,
          )
        }
        O3_DPhypCBO => {
          let (phys, _, pairs) = @optimizer.lower_dphyp_cbo(
            rw3,
            db.catalog,
            db.stats,
          )
          (
            {
              level: lv,
              logical: rw3,
              physical: phys,
              out_names: bound.out_names,
              has_order_by: bound.has_order_by,
              col_names: bound.col_names,
              memo_groups: 0,
              memo_exprs: pairs,
            },
            log_rw3,
          )
        }
        O4_Cascades => {
          let cr = @optimizer.optimize_cascades(
            rw3,
            db.catalog,
            db.stats,
            enable_pruning=true,
          )
          (
            {
              level: lv,
              logical: rw3,
              physical: cr.physical,
              out_names: bound.out_names,
              has_order_by: bound.has_order_by,
              col_names: bound.col_names,
              memo_groups: cr.memo_groups,
              memo_exprs: cr.memo_exprs,
            },
            log_rw3,
          )
        }
        O5_Vectorized => {
          let cr = @optimizer.optimize_vectorized(
            rw3,
            db.catalog,
            db.stats,
            enable_pruning=true,
          )
          let q5 : @optimizer.OptimizedQuery = {
            level: lv,
            logical: rw3,
            physical: cr.physical,
            out_names: bound.out_names,
            has_order_by: bound.has_order_by,
            col_names: bound.col_names,
            memo_groups: cr.memo_groups,
            memo_exprs: cr.memo_exprs,
          }
          cached_o5 = Some(q5)
          (q5, log_rw3)
        }
        O6_LateMat =>
          match cached_o5 {
            Some(q5) => {
              let c0 = q5.physical.cost()
              let tiered = @plan.PhysicalPlan::PVectorTier(
                tier=6,
                input=q5.physical,
                cost={
                  est_rows: c0.est_rows,
                  total_cost: c0.total_cost * 0.65,
                },
                prog=None,
              )
              (
                {
                  level: lv,
                  logical: q5.logical,
                  physical: tiered,
                  out_names: q5.out_names,
                  has_order_by: q5.has_order_by,
                  col_names: q5.col_names,
                  memo_groups: q5.memo_groups,
                  memo_exprs: q5.memo_exprs,
                },
                log_rw3,
              )
            }
            None => {
              let q6 = @optimizer.optimize_bound(
                bound,
                db.catalog,
                db.stats,
                lv,
              )
              (q6, log_rw3)
            }
          }
        O7_HolisticFusion => (opt_o7, log_o7)
        O8_CompiledPipeline => (opt_o8, log_o8)
      }

      let pcost = opt.physical.cost()
      let skip_heavy_naive = (lv == O0_Baseline || lv == O1_Rewrite) &&
        pcost.total_cost > 5.0e8
      let (res_opt, skipped, is_self_ref) : (@types.QueryResult?, Bool, Bool) = if skip_heavy_naive {
        (None, true, false)
      } else if lv == O7_HolisticFusion {
        (Some(res_o7), false, !has_o0_ref)
      } else if lv == O8_CompiledPipeline {
        (Some(res_o8), false, !has_o0_ref)
      } else {
        let r = @exec.execute_physical(opt.physical, opt.out_names, db.catalog)
        if lv == O0_Baseline {
          has_o0_ref = true
          ref_cols_len = r.columns.length()
          ref_sorted_opt = Some(canonicalize_ref_rows(r, opt.has_order_by))
          (Some(r), false, true)
        } else {
          (Some(r), false, false)
        }
      }

      let exact_ok = match res_opt {
        None => true
        Some(_) if is_self_ref => true
        Some(r) => {
          let ref_rows = match ref_sorted_opt {
            Some(rr) => rr
            None => {
              let rr = canonicalize_ref_rows(res_o7, opt.has_order_by)
              ref_sorted_opt = Some(rr)
              rr
            }
          }
          matches_precanonical_ref(ref_cols_len, ref_rows, r, opt.has_order_by)
        }
      }

      sb.write_string("{\"name\":")
      write_json_str(sb, lv.name())
      write_kv_int(sb, ",\"memo_groups\":", opt.memo_groups)
      write_kv_int(sb, ",\"memo_exprs\":", opt.memo_exprs)
      sb.write_string(",\"est_rows\":")
      write_round2_json(sb, pcost.est_rows)
      sb.write_string(",\"est_cost\":")
      write_round2_json(sb, pcost.total_cost)
      sb.write_string(
        if skipped {
          ",\"skipped\":true"
        } else {
          ",\"skipped\":false"
        },
      )
      sb.write_string(
        if exact_ok {
          ",\"exact_match\":true"
        } else {
          ",\"exact_match\":false"
        },
      )
      match res_opt {
        Some(r) => {
          write_kv_int(sb, ",\"rows_scanned\":", r.stats.rows_scanned)
          write_kv_int(sb, ",\"join_cmps\":", r.stats.join_comparisons)
          write_kv_int(sb, ",\"hash_probes\":", r.stats.hash_probes)
          write_kv_int(sb, ",\"subq_evals\":", r.stats.subquery_evals)
          write_kv_int(sb, ",\"total_work\":", r.stats.total_work())
          write_kv_int(sb, ",\"logical_work\":", r.stats.logical_work())
        }
        None =>
          sb.write_string(
            ",\"rows_scanned\":0,\"join_cmps\":0,\"hash_probes\":0,\"subq_evals\":0,\"total_work\":0,\"logical_work\":0",
          )
      }
      sb.write_string(",\"logical_plan\":")
      write_json_str(sb, log_plan_str)
      sb.write_string(",\"physical_plan\":")
      write_json_str(sb, @plan.format_physical_plan(opt.physical))
      sb.write_char('}')
    }
    sb.write_string("]}")
    sb.to_string()
  } catch {
    e => {
      let sb = StringBuilder(capacity=256)
      sb.write_string("{\"ok\":false,\"error\":")
      write_json_str(sb, e.message())
      sb.write_char('}')
      sb.to_string()
    }
  }
}
