///|
/// Round 10 (`R10-W2-06`): web_api JSON escaping consistency with CLI output.

///|
fn check_web_string(s : String, expected : String) -> Unit raise {
  let response = inspect_query_json("SELECT '" + s + "' AS value")
  assert_true(response.contains("\"rows\":[[" + expected + "]]"))
}

///|
test "Round 10 audit fixes: workbench returns escaped SQL strings" {
  let input = "\u{0}\u{1}\u{7}\u{8}\u{b}\u{c}\n\r\t\u{1f}\"\\\u{7f}中文🚀"
  let expected = "\"\\u0000\\u0001\\u0007\\b\\u000b\\f\\n\\r\\t\\u001f\\\"\\\\\u{7f}中文🚀\""
  check_web_string(input, expected)
  check_web_string("", "\"\"")
  check_web_string(
    "a\"b\\c\nd\te\rf\u{1}g", "\"a\\\"b\\\\c\\nd\\te\\rf\\u0001g\"",
  )
  check_web_string("中文🚀", "\"中文🚀\"")
}
