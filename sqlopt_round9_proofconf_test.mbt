///|
/// Round 9 Scout: Formal verification obligations for bounded Top-K heap/window
/// acceptance, Clustered CSR probe windows, 64-row SWAR predicate bitmap ranges,
/// and chained hash probe termination, plus `LIMIT INT32_MAX + OFFSET` overflow
/// regression coverage across all optimizer tiers.

///|
test "Round 9: Formal verification theorems (@verified) runtime cross-check" {
  assert_true(@verified.topk_heap_accept(0, 3, false))
  assert_true(@verified.topk_heap_accept(3, 3, true))
  assert_true(!@verified.topk_heap_accept(3, 3, false))
  assert_eq(@verified.csr_probe_run_len(2, 5, 3, 4, 10), 1)
  assert_eq(@verified.csr_probe_run_len(0, 2, 5, 8, 10), 0)
  assert_eq(@verified.csr_probe_run_len(0, 10, 2, 8, 10), 6)
  assert_eq(@verified.csr_scan_clamp_end(5, 3, 10), 5)
  assert_eq(@verified.csr_scan_clamp_end(2, 7, 10), 7)
  assert_eq(@verified.swar_word_bit_range(0, 0, 100), 64)
  assert_eq(@verified.swar_word_bit_range(64, 70, 100), 36)
  assert_eq(@verified.swar_word_bit_range(0, 10, 20), 20)
  let chain : FixedArray[Int32] = [1, 2, -1]
  assert_eq(@verified.hash_chain_step_terminates(0, chain, 3), 1)
  assert_eq(@verified.hash_chain_step_terminates(1, chain, 3), 2)
  assert_eq(@verified.hash_chain_step_terminates(2, chain, 3), -1)
}

///|
test "Round 9: LIMIT INT32_MAX + OFFSET overflow regression (O0 === ... === O7)" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script =
    #|CREATE TABLE t (id INT NOT NULL, name TEXT NOT NULL);
    #|INSERT INTO t VALUES (1, 'a'), (2, 'b'), (3, 'c'), (4, 'd'), (5, 'e'), (6, 'f');
    #|ANALYZE;
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  let queries = [
    "SELECT id, name FROM t ORDER BY id ASC LIMIT 2147483647 OFFSET 2", "SELECT id FROM t ORDER BY id ASC LIMIT 2147483647 OFFSET 2147483647",
    "SELECT id FROM t ORDER BY id ASC LIMIT 0 OFFSET 3", "SELECT id FROM t ORDER BY id ASC LIMIT 5 OFFSET 6",
  ]
  for q in queries {
    let r0 = db0.query(q)
    assert_true(@types.results_equiv(r0, db7.query(q), ordered=true))
    for
      lv in [
        @plan.OptLevel::O1_Rewrite,
        O2_Physical,
        O3_DPhypCBO,
        O4_Cascades,
        O5_Vectorized,
        O6_LateMat,
      ] {
      assert_true(
        @types.results_equiv(r0, db7.query_with_level(q, lv), ordered=true),
      )
    }
  }
  let r = db0.query(queries[0])
  assert_eq(r.rows.length(), 4)
  assert_true(@types.value_equiv(r.rows[0][0], Int(3)))
}
