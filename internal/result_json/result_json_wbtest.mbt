///|
/// Round 10 (`R10-W2-06`): RFC 8259 JSON escaping for CLI and Web output.

///|
fn r10_af_json_escape(s : String) -> String {
  let sb = StringBuilder()
  write_string(sb, s)
  sb.to_string()
}

///|
fn r10_af_json_cell(v : @types.Value) -> String {
  let sb = StringBuilder()
  write_cell(sb, v)
  sb.to_string()
}

///|
fn r10_af_expected_control(c : Int32) -> String {
  match c {
    0x08 => "\\b"
    0x0c => "\\f"
    0x0a => "\\n"
    0x0d => "\\r"
    0x09 => "\\t"
    _ => {
      let sb = StringBuilder()
      sb.write_string("\\u00")
      sb.write_char(hex_digit(c >> 4))
      sb.write_char(hex_digit(c))
      sb.to_string()
    }
  }
}

///|
test "Round 10 audit fixes: write_string full control characters, quotes, backslash, DEL and UTF-8" {
  let input = "\u{0}\u{1}\u{7}\u{8}\u{b}\u{c}\n\r\t\u{1f}\"\\\u{7f}中文🚀"
  let expected = "\"\\u0000\\u0001\\u0007\\b\\u000b\\f\\n\\r\\t\\u001f\\\"\\\\\u{7f}中文🚀\""
  assert_eq(r10_af_json_escape(input), expected)

  // Every U+0000..U+001F control character is escaped per RFC 8259 §7.
  for c in 0..<32 {
    let ch = c.unsafe_to_char()
    let out = r10_af_json_escape(ch.to_string())
    assert_eq(out, "\"" + r10_af_expected_control(c) + "\"")
  }

  // A168 payload values.
  assert_eq(r10_af_json_escape("a\"b"), "\"a\\\"b\"")
  assert_eq(r10_af_json_escape("a\\b"), "\"a\\\\b\"")
  assert_eq(r10_af_json_escape("line1\nline2"), "\"line1\\nline2\"")
  assert_eq(r10_af_json_escape("tab\there"), "\"tab\\there\"")
  assert_eq(r10_af_json_escape("cr\rhere"), "\"cr\\rhere\"")
  assert_eq(r10_af_json_escape("ctrl\u{1}char"), "\"ctrl\\u0001char\"")
  assert_eq(r10_af_json_escape("中文🚀"), "\"中文🚀\"")
  assert_eq(r10_af_json_escape("weird\"col"), "\"weird\\\"col\"")

  // Empty and long strings: no truncation, no double escaping.
  assert_eq(r10_af_json_escape(""), "\"\"")
  let long_in = StringBuilder()
  let long_exp = StringBuilder()
  for _ in 0..<100 {
    long_in.write_string("x")
    long_in.write_char((1).unsafe_to_char())
    long_exp.write_string("x\\u0001")
  }
  assert_eq(
    r10_af_json_escape(long_in.to_string()),
    "\"" + long_exp.to_string() + "\"",
  )
}

///|
test "Round 10 audit fixes: write_cell types and control characters" {
  let nan = 0.0 / 0.0
  let inf = 1.0 / 0.0
  assert_eq(r10_af_json_cell(@types.Value::Null), "null")
  assert_eq(r10_af_json_cell(@types.Value::Bool(true)), "true")
  assert_eq(r10_af_json_cell(@types.Value::Bool(false)), "false")
  assert_eq(r10_af_json_cell(@types.Value::Int(-2147483648)), "-2147483648")
  assert_eq(r10_af_json_cell(@types.Value::Float(nan)), "null")
  assert_eq(r10_af_json_cell(@types.Value::Float(inf)), "null")
  assert_eq(r10_af_json_cell(@types.Value::Float(-inf)), "null")
  let neg_zero = r10_af_json_cell(@types.Value::Float(-0.0))
  assert_true(neg_zero == "-0.0" || neg_zero == "0.0")
  assert_eq(
    r10_af_json_cell(@types.Value::Str("a\"b\\c\nd\te\rf\u{1}g")),
    "\"a\\\"b\\\\c\\nd\\te\\rf\\u0001g\"",
  )
  assert_eq(r10_af_json_cell(@types.Value::Str("中文🚀")), "\"中文🚀\"")
}

///|
test "preview limits rows without changing the full result, column labels or precision" {
  let result : @types.QueryResult = {
    columns: ["x", "x"],
    rows: [[Float(1.23456789), Null], [Int(2), Str("line\nbreak")]],
    stats: @types.ExecStats::new(),
  }
  let preview = StringBuilder()
  write_result_fields(preview, result, limit=1)
  assert_eq(
    preview.to_string(),
    "\"columns\":[\"x\",\"x\"],\"rows\":[[1.23456789,null]]",
  )
  let full = StringBuilder()
  write_result_fields(full, result)
  assert_eq(
    full.to_string(),
    "\"columns\":[\"x\",\"x\"],\"rows\":[[1.23456789,null],[2,\"line\\nbreak\"]]",
  )
}
