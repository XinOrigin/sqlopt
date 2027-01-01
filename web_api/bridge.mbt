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
#export_name("reset_tpch_json")
pub fn reset_tpch_json(scale : Int32) -> String {
  try {
    let eff = if scale < 1 { 1 } else if scale > 5 { 5 } else { scale }
    let d = @sqlopt.Database::tpch(scale=eff, level=O7_HolisticFusion)
    global_state.db = Some(d)
    "{\"ok\":true,\"scale\":" + eff.to_string() + "}"
  } catch {
    e => @result_json.error(e)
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
    e => @result_json.error(e)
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
    @result_json.write_string(sb, q.id)
    sb.write_string(",\"title\":")
    @result_json.write_string(sb, q.title)
    sb.write_string(",\"category\":")
    @result_json.write_string(sb, q.category)
    sb.write_string(",\"sql\":")
    @result_json.write_string(sb, q.sql)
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
      @result_json.write_string(sb, tname)
      write_kv_int(sb, ",\"rows\":", tbl.row_count())
      sb.write_string(",\"columns\":[")
      let tstats_opt = db.stats.tables.get(tname)
      for ci in 0..<tbl.columns.length() {
        if ci > 0 {
          sb.write_char(',')
        }
        let col = tbl.columns[ci]
        sb.write_string("{\"name\":")
        @result_json.write_string(sb, col.name)
        sb.write_string(",\"type\":")
        @result_json.write_string(sb, @result_json.data_type_name(col.col_type))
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
                  @result_json.write_cell(sb, cs.mcv[mi].0)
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
    e => @result_json.error(e)
  }
}

///|
fn write_level(
  sb : StringBuilder,
  tier : @query.LevelReport,
  reference : @plan.OptLevel,
) -> Unit {
  sb.write_string("{\"name\":")
  @result_json.write_string(sb, tier.level.name())
  write_kv_int(sb, ",\"memo_groups\":", tier.memo_groups)
  write_kv_int(sb, ",\"memo_exprs\":", tier.memo_exprs)
  sb.write_string(",\"est_rows\":")
  write_round2_json(sb, tier.cost.est_rows)
  sb.write_string(",\"est_cost\":")
  write_round2_json(sb, tier.cost.total_cost)
  sb.write_string(",\"reference_level\":")
  @result_json.write_string(sb, reference.name())
  // Keep the legacy booleans. A reference matches itself by definition,
  // while only "match" and "mismatch" represent an actual comparison.
  sb.write_string(
    match tier.comparison {
      Skipped =>
        ",\"skipped\":true,\"exact_match\":false,\"comparison\":\"skipped\""
      Reference =>
        ",\"skipped\":false,\"exact_match\":true,\"comparison\":\"reference\""
      Matched =>
        ",\"skipped\":false,\"exact_match\":true,\"comparison\":\"match\""
      Mismatched =>
        ",\"skipped\":false,\"exact_match\":false,\"comparison\":\"mismatch\""
    },
  )
  let stats = tier.stats
  write_kv_int(sb, ",\"rows_scanned\":", stats.rows_scanned)
  write_kv_int(sb, ",\"join_cmps\":", stats.join_comparisons)
  write_kv_int(sb, ",\"hash_probes\":", stats.hash_probes)
  write_kv_int(sb, ",\"subq_evals\":", stats.subquery_evals)
  write_kv_int(sb, ",\"total_work\":", stats.total_work())
  write_kv_int(sb, ",\"logical_work\":", stats.logical_work())
  sb.write_string(",\"logical_plan\":")
  @result_json.write_string(sb, tier.logical_plan)
  sb.write_string(",\"physical_plan\":")
  @result_json.write_string(sb, tier.physical_plan)
  sb.write_char('}')
}

///|
/// Encode the inspection report and a bounded preview of the O7 result.
#export_name("inspect_query_json")
pub fn inspect_query_json(sql_text : String) -> String {
  try {
    let db = ensure_db()
    let report = @query.inspect(db.catalog, db.stats, sql_text)
    let result = report.result
    let sb = StringBuilder(capacity=8192)
    sb.write_string("{\"ok\":true,")
    @result_json.write_result_fields(sb, result, limit=100)
    write_kv_int(sb, ",\"total_rows\":", result.rows.length())
    sb.write_string(",\"reference_level\":")
    @result_json.write_string(sb, report.reference_level.name())
    sb.write_string(",\"result_level\":")
    @result_json.write_string(sb, report.result_level.name())
    sb.write_string(",\"levels\":[")
    for i, tier in report.levels {
      if i > 0 {
        sb.write_char(',')
      }
      write_level(sb, tier, report.reference_level)
    }
    sb.write_string("]}")
    sb.to_string()
  } catch {
    e => @result_json.error(e)
  }
}
