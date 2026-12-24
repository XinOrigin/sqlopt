///|
/// Round 10 (`R10-W2-06`): web_api JSON escaping consistency with CLI output.

///|
fn r10_af_web_json_str(s : String) -> String {
  let sb = StringBuilder()
  write_json_str(sb, s)
  sb.to_string()
}

///|
test "Round 10 audit fixes: web_api write_json_str matches CLI RFC 8259 escaping" {
  let input = "\u{0}\u{1}\u{7}\u{8}\u{b}\u{c}\n\r\t\u{1f}\"\\\u{7f}中文🚀"
  let expected = "\"\\u0000\\u0001\\u0007\\b\\u000b\\f\\n\\r\\t\\u001f\\\"\\\\\u{7f}中文🚀\""
  assert_eq(r10_af_web_json_str(input), expected)
  assert_eq(r10_af_web_json_str(""), "\"\"")
  assert_eq(
    r10_af_web_json_str("a\"b\\c\nd\te\rf\u{1}g"),
    "\"a\\\"b\\\\c\\nd\\te\\rf\\u0001g\"",
  )
  assert_eq(r10_af_web_json_str("中文🚀"), "\"中文🚀\"")
}
