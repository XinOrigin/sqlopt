///|
/// Round 6 (`O6_LateMat`) Deep Audit:
/// - 64-Row Block `IntZoneMap`, `FloatZoneMap`, & `StrDictBloom` (`single_did_w` + `bloom_w`) Skipping
///   across all-NULL blocks, uniform blocks, and straddling boundary blocks
/// - `SelBatch` Selection-Vector Zero-Gather Scans, Semi/Anti Composition, & Lazy `StrCol` Gathers
/// - Top-K Bounded Insertion Sort (`PLimit` + `PSort` with `OFFSET`)
/// - 150-Query QuickCheck Differential Fuzzing (`O6_LateMat === O0_Baseline`)

///|
test "O6_LateMat 64-row ZoneMap & StrDictBloom skipping on 320-row multi-block table + Top-K OFFSET" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db6 = @sqlopt.Database::new(level=O6_LateMat)
  let ddl = "CREATE TABLE events (id INT NOT NULL, blk INT, score FLOAT, kind TEXT);"
  let _ = db0.exec_script(ddl)
  let _ = db6.exec_script(ddl)

  // Construct 5 distinct 64-row SWAR blocks (320 rows total):
  // - Block 0 (0..63): all `blk = NULL`, `kind = NULL` (tests `!non_empty_w` & `single_did_w == -2`!)
  // - Block 1 (64..127): uniform `blk = 10`, `kind = 'COLD'` (tests `single_did_w == did` & `mn == mx`!)
  // - Block 2 (128..191): `blk = 100..163`, `kind = 'WARM'` (pruned by `blk >= 500`!)
  // - Block 3 (192..255): straddling `blk = 480..543`, mixed `'HOT'`/`'WARM'`
  // - Block 4 (256..319): all `blk = 900..963`, `kind = 'HOT'` (full-block ZoneMap acceptance!)
  let sb = StringBuilder()
  sb.write_string("INSERT INTO events VALUES ")
  for r in 0..<320 {
    if r > 0 {
      sb.write_string(", ")
    }
    let w = r / 64
    let (blk_s, sc_s, k_s) = if w == 0 {
      ("NULL", "NULL", "NULL")
    } else if w == 1 {
      ("10", "5.5", "'COLD'")
    } else if w == 2 {
      ((100 + r % 64).to_string(), "25.0", "'WARM'")
    } else if w == 3 {
      let kv = if r % 2 == 0 { "'HOT'" } else { "'WARM'" }
      ((480 + r % 64).to_string(), (r * 2).to_string() + ".25", kv)
    } else {
      ((900 + r % 64).to_string(), (1000 - r).to_string() + ".75", "'HOT'")
    }
    sb.write_string(
      "(" + r.to_string() + ", " + blk_s + ", " + sc_s + ", " + k_s + ")",
    )
  }
  sb.write_string(";\nANALYZE;")
  let _ = db0.exec_script(sb.to_string())
  let _ = db6.exec_script(sb.to_string())

  // 1. ZoneMap pruning (`blk >= 500 AND kind = 'HOT'`): skips Blocks 0, 1, 2 completely!
  let q_zm = "SELECT kind, COUNT(*), SUM(score) FROM events WHERE blk >= 500 AND kind = 'HOT' GROUP BY kind"
  let r0 = db0.query(q_zm)
  let r6 = db6.query(q_zm)
  assert_true(@types.results_equiv(r0, r6, ordered=false))
  // Only 2 of 5 64-row blocks (Blocks 3 & 4) can survive ZoneMap pre-check!
  assert_true(r6.stats.rows_scanned <= 2)

  // 2. Top-K Bounded Sort with `LIMIT 7 OFFSET 3`
  let q_topk = "SELECT id, blk, score FROM events WHERE kind <> 'COLD' ORDER BY score DESC, id ASC LIMIT 7 OFFSET 3"
  assert_true(
    @types.results_equiv(db0.query(q_topk), db6.query(q_topk), ordered=true),
  )
}

///|
test "QuickCheck 150 randomized SQL queries: O6_LateMat === O0_Baseline" {
  let (cat, stats) = @bench_suite.build_adversarial_fuzz_catalog()
  @quickcheck.check(
    (seed : UInt64) => {
      let q = @bench_suite.gen_fuzz_sql(seed)
      @bench_suite.check_fuzz_query_equiv(cat, stats, q, O6_LateMat)
    },
    count=150U,
    seed=20261226UL,
    counterexample_context=(seed : UInt64) => @bench_suite.gen_fuzz_sql(seed),
  )
}

///|
test "O6_LateMat 12-query TPC-H suite >=30% work reduction and exact equivalence over O0_Baseline" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=2)
  let (_, ref_res) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O0_Baseline,
    repeats=1,
  )
  let (s5, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O5_Vectorized,
    repeats=1,
    reference=Some(ref_res),
  )
  let (s6, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O6_LateMat,
    repeats=1,
    reference=Some(ref_res),
  )
  assert_true(s6.total_work.to_double() <= s5.total_work.to_double() * 0.70)
}

///|
test "O6_LateMat ClusteredCSR run-offset join and duplicate-key fallback equivalence" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db6 = @sqlopt.Database::new(level=O6_LateMat)
  let script =
    #|CREATE TABLE items (k INT NOT NULL, tag TEXT, val FLOAT);
    #|CREATE TABLE refs (rk INT, mul INT);
    #|INSERT INTO items VALUES
    #|  (10, 'A', 1.5), (10, 'B', 2.5),
    #|  (12, 'A', 3.0),
    #|  (15, 'A', 4.0), (15, 'A', 5.0), (15, 'C', 6.0);
    #|INSERT INTO refs VALUES (10, 2), (10, 3), (13, 5), (15, 4), (NULL, 9);
    #|ANALYZE;
  let _ = db0.exec_script(script)
  let _ = db6.exec_script(script)

  let q_inner = "SELECT i.tag, COUNT(*), SUM(i.val * r.mul) FROM items i JOIN refs r ON i.k = r.rk WHERE i.tag = 'A' GROUP BY i.tag"
  assert_true(
    @types.results_equiv(db0.query(q_inner), db6.query(q_inner), ordered=false),
  )

  let q_left = "SELECT r.mul, COUNT(i.k) FROM refs r LEFT JOIN items i ON r.rk = i.k AND i.tag = 'A' GROUP BY r.mul ORDER BY r.mul ASC"
  assert_true(
    @types.results_equiv(db0.query(q_left), db6.query(q_left), ordered=true),
  )
}
