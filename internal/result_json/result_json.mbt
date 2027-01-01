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
pub fn write_string(sb : StringBuilder, s : String) -> Unit {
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
/// Use the full SQL value for JSON. Rounding belongs to display-only
/// metrics such as estimated costs, never to query results.
pub fn write_cell(sb : StringBuilder, v : @types.Value) -> Unit {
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
    Str(s) => write_string(sb, s)
  }
}

///|
pub fn data_type_name(dt : @types.DataType) -> String {
  match dt {
    TInt => "INT"
    TFloat => "FLOAT"
    TStr => "TEXT"
    TBool => "BOOL"
    TNull => "NULL"
  }
}

///|
pub fn write_rows(
  sb : StringBuilder,
  rows : Array[Array[@types.Value]],
  limit? : Int32,
) -> Unit {
  let count = match limit {
    Some(n) if n < rows.length() => n
    _ => rows.length()
  }
  sb.write_char('[')
  for i in 0..<count {
    if i > 0 {
      sb.write_char(',')
    }
    sb.write_char('[')
    for j, value in rows[i] {
      if j > 0 {
        sb.write_char(',')
      }
      write_cell(sb, value)
    }
    sb.write_char(']')
  }
  sb.write_char(']')
}

///|
/// Append the shared fields inside a JSON object. Only the web preview
/// passes a limit. The full result remains available for comparisons.
pub fn write_result_fields(
  sb : StringBuilder,
  result : @types.QueryResult,
  limit? : Int32,
) -> Unit {
  sb.write_string("\"columns\":[")
  for i, column in result.columns {
    if i > 0 {
      sb.write_char(',')
    }
    write_string(sb, column)
  }
  sb.write_string("],\"rows\":")
  write_rows(sb, result.rows, limit?)
}

///|
pub fn error(e : @types.SqlOptError) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"ok\":false,\"error\":")
  write_string(sb, e.message())
  sb.write_char('}')
  sb.to_string()
}
