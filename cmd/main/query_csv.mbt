///|
/// Keep NULL distinct from empty text and from the literal string "NULL".
fn write_csv_field(out : StringBuilder, field : String) -> Unit {
  if field.is_empty() || field == "NULL" || field.contains_any(chars=",\"\r\n") {
    out.write_char('"')
    out.write_string(field.replace_all(old="\"", new="\"\""))
    out.write_char('"')
  } else {
    out.write_string(field)
  }
}

///|
/// Format by position to preserve duplicate column names. The caller writes
/// the final newline, including for a header-only result.
fn format_query_csv(result : @types.QueryResult) -> String {
  let out = StringBuilder()
  for i, name in result.columns {
    if i > 0 {
      out.write_char(',')
    }
    write_csv_field(out, name)
  }
  for row in result.rows {
    out.write_char('\n')
    for i, value in row {
      if i > 0 {
        out.write_char(',')
      }
      match value {
        Null => out.write_string("NULL")
        Str(s) => write_csv_field(out, s)
        Float(f) => out.write_string(f.to_string())
        Int(n) => out.write_string(n.to_string())
        Bool(b) => out.write_string(if b { "true" } else { "false" })
      }
    }
  }
  out.to_string()
}

///|
const QUERY_USAGE = "Usage: sqlopt query --csv [--setup <script>] <select>"

///|
fn parse_query_args(args : Array[String]) -> (String?, String)? {
  match args {
    [_, "query", "--csv", sql] if sql != "--setup" && !sql.trim().is_empty() =>
      Some((None, sql))
    [_, "query", "--csv", "--setup", setup, sql] if !sql.trim().is_empty() =>
      Some((Some(setup), sql))
    _ => None
  }
}

///|
fn run_query_cli(args : Array[String]) -> Unit {
  if args is [_, "query", "--help"] {
    println(QUERY_USAGE)
    return
  }
  guard parse_query_args(args) is Some((setup, sql)) else {
    eprintln(QUERY_USAGE)
    @env.exit(2)
  }
  let db = @sqlopt.Database::new()
  try {
    if setup is Some(script) {
      let _ = db.exec_script(script)
    }
    println(format_query_csv(db.query(sql)))
  } catch {
    e => {
      eprintln(e.message())
      @env.exit(1)
    }
  }
}
