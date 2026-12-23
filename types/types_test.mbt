///|
test "three-valued SQL logic truth tables" {
  assert_eq(
    @types.TriBool::True.and_(@types.TriBool::Unknown),
    @types.TriBool::Unknown,
  )
  assert_eq(
    @types.TriBool::False.and_(@types.TriBool::Unknown),
    @types.TriBool::False,
  )
  assert_eq(
    @types.TriBool::True.or_(@types.TriBool::Unknown),
    @types.TriBool::True,
  )
  assert_eq(
    @types.TriBool::False.or_(@types.TriBool::Unknown),
    @types.TriBool::Unknown,
  )
  assert_eq(@types.TriBool::Unknown.not(), @types.TriBool::Unknown)
}

///|
test "NULL equality vs group equivalence" {
  assert_eq(
    @types.sql_eq(@types.Value::Null, @types.Value::Null),
    @types.TriBool::Unknown,
  )
  assert_eq(
    @types.sql_eq(@types.Value::Int(7), @types.Value::Float(7.0)),
    @types.TriBool::True,
  )
  assert_true(@types.value_equiv(@types.Value::Null, @types.Value::Null))
  assert_true(
    @types.value_equiv(@types.Value::Int(42), @types.Value::Float(42.0)),
  )
}

///|
test "multiset vs ordered QueryResult equivalence" {
  let r1 : @types.QueryResult = {
    columns: ["id", "v"],
    rows: [
      [@types.Value::Int(2), @types.Value::Null],
      [@types.Value::Int(1), @types.Value::Str("a")],
    ],
    stats: @types.ExecStats::new(),
  }
  let r2 : @types.QueryResult = {
    columns: ["id", "v"],
    rows: [
      [@types.Value::Int(1), @types.Value::Str("a")],
      [@types.Value::Int(2), @types.Value::Null],
    ],
    stats: @types.ExecStats::new(),
  }
  assert_true(@types.results_equiv(r1, r2, ordered=false))
  assert_false(@types.results_equiv(r1, r2, ordered=true))
}
