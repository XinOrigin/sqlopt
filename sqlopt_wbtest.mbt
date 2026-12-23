///|
/// Whitebox sanity test for Database default level.
test "default database level starts at O7_HolisticFusion" {
  let db = Database::new()
  assert_eq(db.default_level, @plan.OptLevel::O7_HolisticFusion)
  let db0 = Database::new(level=O0_Baseline)
  assert_eq(db0.default_level, @plan.OptLevel::O0_Baseline)
}
