///|
#cfg(target="js")
test "JS CLI args drop the Node executable and preserve the script slot" {
  assert_eq(normalize_cli_args(["node", "sqlopt.js", "--dump-tpch", "1"]), [
    "sqlopt.js", "--dump-tpch", "1",
  ])
}

///|
#cfg(not(target="js"))
test "non-JS CLI args keep the host-provided program slot" {
  let args = ["sqlopt", "--dump-tpch", "1"]
  assert_eq(normalize_cli_args(args), args)
}
