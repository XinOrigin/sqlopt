///|
fn pct_reduction(before : Double, after : Double) -> String {
  if before <= 0.0 {
    return "0.0%"
  }
  let pct = ((before - after) / before * 1000.0).round() / 10.0
  pct.to_string() + "%"
}

///|
fn round1(v : Double) -> String {
  ((v * 10.0).round() / 10.0).to_string()
}

///|
fn parse_pos_int(s : String, default_val : Int32) -> Int32 {
  let mut acc = 0
  let mut any = false
  for ch in s {
    if ch >= '0' && ch <= '9' {
      acc = acc * 10 + (ch.to_int() - '0'.to_int())
      any = true
    } else {
      return default_val
    }
  }
  if any {
    acc
  } else {
    default_val
  }
}

///|
fn parse_opt_level(s : String) -> @plan.OptLevel {
  match s {
    "O0" | "O0_Baseline" => O0_Baseline
    "O1" | "O1_Rewrite" => O1_Rewrite
    "O2" | "O2_Physical" => O2_Physical
    "O3" | "O3_DPhypCBO" => O3_DPhypCBO
    "O4" | "O4_Cascades" => O4_Cascades
    "O5" | "O5_Vectorized" => O5_Vectorized
    "O6" | "O6_LateMat" => O6_LateMat
    "O8" | "O8_CompiledPipeline" => O8_CompiledPipeline
    _ => O7_HolisticFusion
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
fn write_json_escaped(sb : StringBuilder, s : String) -> Unit {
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
fn write_json_cell(sb : StringBuilder, v : @types.Value) -> Unit {
  match v {
    Null => sb.write_string("null")
    Bool(b) => sb.write_string(if b { "true" } else { "false" })
    Int(i) => sb.write_string(i.to_string())
    Float(f) =>
      if f.is_nan() || f.is_inf() {
        sb.write_string("null")
      } else {
        let s = f.to_string()
        sb.write_string(s)
        if !s.contains(".") && !s.contains("e") && !s.contains("E") {
          sb.write_string(".0")
        }
      }
    Str(s) => write_json_escaped(sb, s)
  }
}

///|
fn dt_json_name(dt : @types.DataType) -> String {
  match dt {
    TInt => "INT"
    TFloat => "FLOAT"
    TStr => "TEXT"
    TBool => "BOOL"
    TNull => "NULL"
  }
}

///|
fn dump_tpch_json(scale : Int32) -> String raise @types.SqlOptError {
  let (cat, _) = @bench_suite.build_tpch_catalog(scale~)
  let sb = StringBuilder()
  sb.write_string("{\"tables\":[")
  let tnames = cat.table_names()
  for ti in 0..<tnames.length() {
    if ti > 0 {
      sb.write_char(',')
    }
    let tbl = cat.get_table(tnames[ti]).unwrap()
    sb.write_string("{\"name\":")
    write_json_escaped(sb, tbl.name)
    sb.write_string(",\"columns\":[")
    for ci in 0..<tbl.columns.length() {
      if ci > 0 {
        sb.write_char(',')
      }
      let c = tbl.columns[ci]
      sb.write_string("{\"name\":")
      write_json_escaped(sb, c.name)
      sb.write_string(",\"type\":")
      write_json_escaped(sb, dt_json_name(c.col_type))
      sb.write_string(
        ",\"nullable\":" + (if c.nullable { "true" } else { "false" }) + "}",
      )
    }
    sb.write_string("],\"rows\":[")
    for ri in 0..<tbl.rows.length() {
      if ri > 0 {
        sb.write_char(',')
      }
      sb.write_char('[')
      let row = tbl.rows[ri]
      for ci in 0..<row.length() {
        if ci > 0 {
          sb.write_char(',')
        }
        write_json_cell(sb, row[ci])
      }
      sb.write_char(']')
    }
    sb.write_string("]}")
  }
  sb.write_string("]}")
  sb.to_string()
}

///|
fn run_conformance_cli(args : Array[String]) -> Unit raise @types.SqlOptError {
  let scale = if args.length() > 2 { parse_pos_int(args[2], 2) } else { 2 }
  let lv = if args.length() > 3 {
    parse_opt_level(args[3])
  } else {
    O7_HolisticFusion
  }
  let db = if scale <= 0 {
    @sqlopt.Database::new(level=lv)
  } else {
    @sqlopt.Database::tpch(scale~, level=lv)
  }
  let mut idx = 4
  while idx < args.length() {
    let arg = args[idx]
    if arg == "--setup" && idx + 1 < args.length() {
      let _ = db.exec_script(args[idx + 1])
      idx += 2
      continue
    }
    if arg.has_prefix("SETUP:") {
      let _ = db.exec_script(arg.unsafe_substring(start=6, end=arg.length()))
      idx += 1
      continue
    }
    try {
      let res = db.query_with_level(arg, lv)
      let sb = StringBuilder()
      sb.write_string("{\"ok\":true,\"columns\":[")
      for ci in 0..<res.columns.length() {
        if ci > 0 {
          sb.write_char(',')
        }
        write_json_escaped(sb, res.columns[ci])
      }
      sb.write_string("],\"rows\":[")
      for ri in 0..<res.rows.length() {
        if ri > 0 {
          sb.write_char(',')
        }
        sb.write_char('[')
        let row = res.rows[ri]
        for ci in 0..<row.length() {
          if ci > 0 {
            sb.write_char(',')
          }
          write_json_cell(sb, row[ci])
        }
        sb.write_char(']')
      }
      sb.write_string("]}")
      println(sb.to_string())
    } catch {
      e => {
        let sb = StringBuilder()
        sb.write_string("{\"ok\":false,\"error\":")
        write_json_escaped(sb, e.message())
        sb.write_char('}')
        println(sb.to_string())
      }
    }
    idx += 1
  }
}

///|
fn run_genbench_cli(args : Array[String]) -> Unit raise @types.SqlOptError {
  let scale = if args.length() > 2 { parse_pos_int(args[2], 50) } else { 50 }
  let lv = if args.length() > 3 {
    parse_opt_level(args[3])
  } else {
    O7_HolisticFusion
  }
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale~)
  let queries = @bench_suite.generic_queries()
  let (s, _) = @bench_suite.evaluate_generic_suite(cat, stats, lv, repeats=10)
  println(
    "### Generic 30-Query Anti-Overfit Suite (`" +
    lv.name() +
    "`, scale=" +
    scale.to_string() +
    ")",
  )
  println(
    "- Total Work: **" +
    s.total_work.to_string() +
    "** | Logical Work: **" +
    s.total_logical_work.to_string() +
    "**",
  )
  println(
    "- Total Plan Time (us): **" +
    round1(s.total_plan_time_us) +
    "** | Total Exec Time (us): **" +
    round1(s.total_exec_time_us) +
    "**",
  )
  println("")
  println(
    "| Query | Rows Out | Work | Logical | Exec (us) | Plan (us) | Holistic |",
  )
  println("| :--- | ---: | ---: | ---: | ---: | ---: | :---: |")
  let mut holistic_cnt = 0
  let json = StringBuilder()
  json.write_string(
    "GENBENCH_JSON:{\"scale\":" + scale.to_string() + ",\"level\":",
  )
  write_json_escaped(json, lv.name())
  json.write_string(
    ",\"total_work\":" +
    s.total_work.to_string() +
    ",\"total_logical_work\":" +
    s.total_logical_work.to_string() +
    ",\"total_plan_us\":" +
    s.total_plan_time_us.to_string() +
    ",\"total_exec_us\":" +
    s.total_exec_time_us.to_string() +
    ",\"queries\":[",
  )
  for i in 0..<queries.length() {
    let q = queries[i]
    let r = s.queries[i]
    let is_holistic = @bench_suite.compiles_to_holistic_program(
      cat,
      stats,
      q.sql,
    )
    if is_holistic {
      holistic_cnt += 1
    }
    println(
      "| " +
      q.id +
      " | " +
      r.output_rows.to_string() +
      " | " +
      r.total_work.to_string() +
      " | " +
      r.logical_work.to_string() +
      " | " +
      round1(r.exec_time_us) +
      " | " +
      round1(r.plan_time_us) +
      " | " +
      (if is_holistic { "yes" } else { "no" }) +
      " |",
    )
    if i > 0 {
      json.write_char(',')
    }
    json.write_string("{\"id\":")
    write_json_escaped(json, q.id)
    json.write_string(
      ",\"rows\":" +
      r.output_rows.to_string() +
      ",\"work\":" +
      r.total_work.to_string() +
      ",\"logical_work\":" +
      r.logical_work.to_string() +
      ",\"exec_us\":" +
      r.exec_time_us.to_string() +
      ",\"plan_us\":" +
      r.plan_time_us.to_string() +
      ",\"holistic\":" +
      (if is_holistic { "true" } else { "false" }) +
      "}",
    )
  }
  json.write_string("]}")
  println("")
  println(
    "HolisticProgram coverage: " +
    holistic_cnt.to_string() +
    "/" +
    queries.length().to_string(),
  )
  println(json.to_string())
}

///|
fn run_genbench_check_cli(
  args : Array[String],
) -> Unit raise @types.SqlOptError {
  let scale = if args.length() > 2 { parse_pos_int(args[2], 2) } else { 2 }
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale~)
  let (s0, ref_res) = @bench_suite.evaluate_generic_suite(
    cat,
    stats,
    O0_Baseline,
    repeats=1,
  )
  let (s7, _) = @bench_suite.evaluate_generic_suite(
    cat,
    stats,
    O7_HolisticFusion,
    repeats=1,
    reference=Some(ref_res),
  )
  let (s8, _) = @bench_suite.evaluate_generic_suite(
    cat,
    stats,
    O8_CompiledPipeline,
    repeats=1,
    reference=Some(ref_res),
  )
  println(
    "GENBENCH_EQ:PASS scale=" +
    scale.to_string() +
    " queries=" +
    s7.queries.length().to_string() +
    " o0_work=" +
    s0.total_work.to_string() +
    " o7_work=" +
    s7.total_work.to_string() +
    " o8_work=" +
    s8.total_work.to_string() +
    " o0_logical=" +
    s0.total_logical_work.to_string() +
    " o7_logical=" +
    s7.total_logical_work.to_string() +
    " o8_logical=" +
    s8.total_logical_work.to_string(),
  )
}

///|
fn round2(v : Double) -> String {
  ((v * 100.0).round() / 100.0).to_string()
}

///|
fn json_double(v : Double) -> String {
  if v.is_nan() || v.is_inf() {
    "0.0"
  } else {
    v.to_string()
  }
}

///|
fn parse_query_filter(s : String) -> Array[String] {
  let out : Array[String] = []
  for part in s.split(",") {
    let tok = part.trim().to_owned()
    if tok.length() > 0 {
      out.push(tok)
    }
  }
  out
}

///|
fn filter_queries(
  queries : Array[@bench_suite.BenchmarkQuery],
  filter : Array[String]?,
) -> Array[@bench_suite.BenchmarkQuery] {
  match filter {
    None => queries
    Some(ids) => {
      let out : Array[@bench_suite.BenchmarkQuery] = []
      for q in queries {
        let mut keep = false
        for id in ids {
          if q.id == id {
            keep = true
          }
        }
        if keep {
          out.push(q)
        }
      }
      out
    }
  }
}

///|
/// Quiet-machine O7/O8 interleaved benchmark CLI.
/// Usage: `main.exe --o8-bench [scale=2] [reps=15] [warmup=2]
///         [--suite generic|tpch] [--queries G01,G07,...]`
/// `reps < 1` is clamped to 1; `warmup < 0` is clamped to 0.
fn run_o8_bench_cli(args : Array[String]) -> Unit raise @types.SqlOptError {
  let mut scale = 2
  let mut reps = 15
  let mut warmup = 2
  let mut suite = "generic"
  let mut filter : Array[String]? = None
  let mut positional = 0
  let mut idx = 2
  while idx < args.length() {
    let arg = args[idx]
    if arg == "--queries" && idx + 1 < args.length() {
      filter = Some(parse_query_filter(args[idx + 1]))
      idx += 2
      continue
    }
    if arg.has_prefix("--queries=") {
      filter = Some(
        parse_query_filter(arg.unsafe_substring(start=10, end=arg.length())),
      )
      idx += 1
      continue
    }
    if arg == "--suite" && idx + 1 < args.length() {
      suite = args[idx + 1]
      idx += 2
      continue
    }
    if arg.has_prefix("--suite=") {
      suite = arg.unsafe_substring(start=8, end=arg.length())
      idx += 1
      continue
    }
    if arg == "--scale" && idx + 1 < args.length() {
      scale = parse_pos_int(args[idx + 1], scale)
      idx += 2
      continue
    }
    if arg == "--reps" && idx + 1 < args.length() {
      reps = parse_pos_int(args[idx + 1], reps)
      idx += 2
      continue
    }
    if arg == "--warmup" && idx + 1 < args.length() {
      warmup = parse_pos_int(args[idx + 1], warmup)
      idx += 2
      continue
    }
    if positional == 0 {
      scale = parse_pos_int(arg, scale)
    } else if positional == 1 {
      reps = parse_pos_int(arg, reps)
    } else if positional == 2 {
      warmup = parse_pos_int(arg, warmup)
    }
    positional += 1
    idx += 1
  }
  let n_reps = if reps < 1 { 1 } else { reps }
  let n_warmup = if warmup < 0 { 0 } else { warmup }
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale~)
  let base_queries = if suite == "tpch" {
    @bench_suite.canonical_queries()
  } else {
    @bench_suite.generic_queries()
  }
  let queries = filter_queries(base_queries, filter)
  let results = @bench_suite.measure_o7_o8_interleaved(
    cat,
    stats,
    queries,
    reps=n_reps,
    warmup=n_warmup,
  )
  let mut total_o7_exec = 0.0
  let mut total_o8_exec = 0.0
  let mut total_o7_plan = 0.0
  let mut total_o8_plan = 0.0
  let mut total_o7_work = 0
  let mut total_o8_work = 0
  let mut total_o7_logical = 0
  let mut total_o8_logical = 0
  let mut work_equal = true
  println(
    "### O8 Compiled Pipeline Interleaved Benchmark (`scale=" +
    scale.to_string() +
    "`, reps=" +
    n_reps.to_string() +
    ", warmup=" +
    n_warmup.to_string() +
    ")",
  )
  println("")
  println(
    "| Query | O7 Exec (us) | O8 Exec (us) | Speedup | O7 Plan (us) | O8 Plan (us) | O7 Work | O8 Work | O7 Logical | O8 Logical | Holistic | Exact |",
  )
  println(
    "| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: | :---: |",
  )
  let json = StringBuilder()
  json.write_string(
    "O8_BENCH_JSON:{\"scale\":" +
    scale.to_string() +
    ",\"reps\":" +
    n_reps.to_string() +
    ",\"warmup\":" +
    n_warmup.to_string() +
    ",\"queries\":[",
  )
  for i in 0..<results.length() {
    let r = results[i]
    let speedup = if r.o8_exec_us > 0.0 {
      r.o7_exec_us / r.o8_exec_us
    } else {
      0.0
    }
    total_o7_exec += r.o7_exec_us
    total_o8_exec += r.o8_exec_us
    total_o7_plan += r.o7_plan_us
    total_o8_plan += r.o8_plan_us
    total_o7_work += r.o7_work
    total_o8_work += r.o8_work
    total_o7_logical += r.o7_logical
    total_o8_logical += r.o8_logical
    if r.o7_work != r.o8_work || r.o7_logical != r.o8_logical {
      work_equal = false
    }
    println(
      "| " +
      r.query_id +
      " | " +
      round1(r.o7_exec_us) +
      " | " +
      round1(r.o8_exec_us) +
      " | " +
      round2(speedup) +
      "x | " +
      round1(r.o7_plan_us) +
      " | " +
      round1(r.o8_plan_us) +
      " | " +
      r.o7_work.to_string() +
      " | " +
      r.o8_work.to_string() +
      " | " +
      r.o7_logical.to_string() +
      " | " +
      r.o8_logical.to_string() +
      " | " +
      (if r.holistic { "yes" } else { "no" }) +
      " | " +
      (if r.exact_match { "yes" } else { "no" }) +
      " |",
    )
    if i > 0 {
      json.write_char(',')
    }
    json.write_string("{\"id\":")
    write_json_escaped(json, r.query_id)
    json.write_string(
      ",\"o7_exec_us\":" +
      json_double(r.o7_exec_us) +
      ",\"o8_exec_us\":" +
      json_double(r.o8_exec_us) +
      ",\"speedup\":" +
      json_double(speedup) +
      ",\"o7_plan_us\":" +
      json_double(r.o7_plan_us) +
      ",\"o8_plan_us\":" +
      json_double(r.o8_plan_us) +
      ",\"o7_work\":" +
      r.o7_work.to_string() +
      ",\"o8_work\":" +
      r.o8_work.to_string() +
      ",\"o7_logical\":" +
      r.o7_logical.to_string() +
      ",\"o8_logical\":" +
      r.o8_logical.to_string() +
      ",\"holistic\":" +
      (if r.holistic { "true" } else { "false" }) +
      ",\"exact_match\":" +
      (if r.exact_match { "true" } else { "false" }) +
      "}",
    )
  }
  let total_speedup = if total_o8_exec > 0.0 {
    total_o7_exec / total_o8_exec
  } else {
    0.0
  }
  println(
    "| **Total** | " +
    round1(total_o7_exec) +
    " | " +
    round1(total_o8_exec) +
    " | " +
    round2(total_speedup) +
    "x | " +
    round1(total_o7_plan) +
    " | " +
    round1(total_o8_plan) +
    " | " +
    total_o7_work.to_string() +
    " | " +
    total_o8_work.to_string() +
    " | " +
    total_o7_logical.to_string() +
    " | " +
    total_o8_logical.to_string() +
    " | " +
    " | " +
    " |",
  )
  json.write_string(
    "],\"total_o7_exec_us\":" +
    json_double(total_o7_exec) +
    ",\"total_o8_exec_us\":" +
    json_double(total_o8_exec) +
    ",\"total_speedup\":" +
    json_double(total_speedup) +
    ",\"total_o7_plan_us\":" +
    json_double(total_o7_plan) +
    ",\"total_o8_plan_us\":" +
    json_double(total_o8_plan) +
    ",\"work_equal\":" +
    (if work_equal { "true" } else { "false" }) +
    "}",
  )
  println("")
  println(json.to_string())
}

///|
fn main {
  let cli_args = @env.args()
  if cli_args.length() >= 2 && cli_args[1] == "--o8-bench" {
    run_o8_bench_cli(cli_args) catch {
      e => println("Error: " + e.message())
    }
    return
  }
  if cli_args.length() >= 2 && cli_args[1] == "--genbench-check" {
    run_genbench_check_cli(cli_args) catch {
      e => println("GENBENCH_EQ:FAIL " + e.message())
    }
    return
  }
  if cli_args.length() >= 2 && cli_args[1] == "--genbench" {
    run_genbench_cli(cli_args) catch {
      e => println("Error: " + e.message())
    }
    return
  }
  if cli_args.length() >= 2 && cli_args[1] == "--dump-tpch" {
    try {
      let sc = if cli_args.length() >= 3 {
        parse_pos_int(cli_args[2], 2)
      } else {
        2
      }
      println(dump_tpch_json(sc))
    } catch {
      e => println("Error: " + e.message())
    }
    return
  }
  if cli_args.length() >= 2 && cli_args[1] == "--conformance" {
    run_conformance_cli(cli_args) catch {
      e => println("Error: " + e.message())
    }
    return
  }
  try {
    let (cat, stats) = @bench_suite.build_tpch_catalog(scale=2)
    let (s0, ref_res) = @bench_suite.evaluate_suite(
      cat,
      stats,
      @plan.OptLevel::O0_Baseline,
      repeats=1,
    )
    let (s1, _) = @bench_suite.evaluate_suite(
      cat,
      stats,
      @plan.OptLevel::O1_Rewrite,
      repeats=3,
      reference=Some(ref_res),
    )
    let (s2, _) = @bench_suite.evaluate_suite(
      cat,
      stats,
      @plan.OptLevel::O2_Physical,
      repeats=10,
      reference=Some(ref_res),
    )
    let (s3, _) = @bench_suite.evaluate_suite(
      cat,
      stats,
      @plan.OptLevel::O3_DPhypCBO,
      repeats=15,
      reference=Some(ref_res),
    )
    let (s4, _) = @bench_suite.evaluate_suite(
      cat,
      stats,
      @plan.OptLevel::O4_Cascades,
      repeats=20,
      reference=Some(ref_res),
    )
    let (s5, _) = @bench_suite.evaluate_suite(
      cat,
      stats,
      @plan.OptLevel::O5_Vectorized,
      repeats=60,
      reference=Some(ref_res),
    )
    let (s6, _) = @bench_suite.evaluate_suite(
      cat,
      stats,
      @plan.OptLevel::O6_LateMat,
      repeats=80,
      reference=Some(ref_res),
    )
    let (s7, _) = @bench_suite.evaluate_suite(
      cat,
      stats,
      @plan.OptLevel::O7_HolisticFusion,
      repeats=80,
      reference=Some(ref_res),
    )
    let (s8, _) = @bench_suite.evaluate_suite(
      cat,
      stats,
      @plan.OptLevel::O8_CompiledPipeline,
      repeats=80,
      reference=Some(ref_res),
    )

    println(
      "==========================================================================",
    )
    println(
      "  sqlopt — Pure-MoonBit Cascades + DPhyp SQL Optimizer & SWAR Engine",
    )
    println(
      "  12-Query Skewed TPC-H Analytical Suite (scale=2, Bit-Exact Verified)",
    )
    println(
      "==========================================================================\n",
    )

    let summaries = [s0, s1, s2, s3, s4, s5, s6, s7, s8]
    println(
      "| Round / Level | Total Work | vs Prev Work | Logical Work | Exec (us) | vs Prev Exec | Plan (us) |",
    )
    println("| :--- | ---: | ---: | ---: | ---: | ---: | ---: |")
    for idx in 0..<summaries.length() {
      let cur = summaries[idx]
      let (w_delta, t_delta) = if idx == 0 {
        ("baseline", "baseline")
      } else {
        let prev = summaries[idx - 1]
        (
          "-" +
          pct_reduction(prev.total_work.to_double(), cur.total_work.to_double()),
          "-" + pct_reduction(prev.total_exec_time_us, cur.total_exec_time_us),
        )
      }
      println(
        "| `" +
        cur.level.name() +
        "` | " +
        cur.total_work.to_string() +
        " | **" +
        w_delta +
        "** | " +
        cur.total_logical_work.to_string() +
        " | " +
        round1(cur.total_exec_time_us) +
        " | **" +
        t_delta +
        "** | " +
        round1(cur.total_plan_time_us) +
        " |",
      )
    }
    println(
      "\nCumulative Speedup (`O0_Baseline` -> `O7_HolisticFusion`, scale=2): " +
      round1(s0.total_exec_time_us / s7.total_exec_time_us) +
      "x faster (" +
      round1(s0.total_work.to_double() / s7.total_work.to_double()) +
      "x less work, -" +
      pct_reduction(s6.total_plan_time_us, s7.total_plan_time_us) +
      " planner time vs O6!)\n",
    )

    println(@bench_suite.format_suite_summary(s6))
    println(@bench_suite.format_suite_summary(s7))
    println(@bench_suite.format_suite_summary(s8))

    let db7 = @sqlopt.Database::{
      catalog: cat,
      stats,
      default_level: O7_HolisticFusion,
    }
    println(
      "### Sample Q02 5-Table Snowflake Plan (`O7_HolisticFusion`) EXPLAIN ANALYZE",
    )
    println("```")
    println(db7.explain(@bench_suite.canonical_queries()[1].sql, analyze=true))
    println("```")
  } catch {
    e => println("Error: " + e.message())
  }
}
