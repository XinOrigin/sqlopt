///|
/// Round 10 (`R10-W2-02` / `R10-2`): `LIKE 'prefix%'` range rewrite.
/// Covers A140–A143 plus contract boundary cases:
/// 1. Basic prefix / case sensitivity / NULL filtering and projection.
/// 2. Backslash literal (no ESCAPE) and `_` fallback.
/// 3. Empty prefix, pure `%`, empty pattern, repeated `%`.
/// 4. Non-prefix patterns and exact `LIKE` fallback.
/// 5. `like_prefix_successor` UTF-16 code-unit carry / 0xFFFF boundary.
/// 6. Clustered range absorption vs non-clustered / nullable scans.
/// 7. Non-string column error preservation and TNull schema fallback.
/// 8. Expression / non-constant pattern fallback.
/// 9. `NOT LIKE` 3VL preservation.
/// 10. O0..O8 result equivalence and O7 === O8 work equality.

///|
fn r10_like_as_int(v : @types.Value) -> Int32 {
  match v {
    Int(i) => i
    _ => abort("Expected Int value")
  }
}

///|
fn r10_like_as_str(v : @types.Value) -> String {
  match v {
    Str(s) => s
    _ => abort("Expected Str value")
  }
}

///|
fn r10_like_as_bool(v : @types.Value) -> Bool {
  match v {
    Bool(b) => b
    _ => abort("Expected Bool value")
  }
}

///|
fn r10_like_assert_ids(
  r : @types.QueryResult,
  expected : Array[Int32],
) -> Unit raise {
  assert_eq(r.rows.length(), expected.length())
  for i in 0..<expected.length() {
    assert_eq(r10_like_as_int(r.rows[i][0]), expected[i])
  }
}

///|
fn r10_like_assert_equiv_all(
  db0 : @sqlopt.Database,
  db7 : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db0.query_with_level(sql_text, @plan.OptLevel::O0_Baseline)
  assert_true(
    @types.results_equiv(
      r0,
      db7.query_with_level(sql_text, @plan.OptLevel::O0_Baseline),
      ordered~,
    ),
  )
  for
    lv in [
      @plan.OptLevel::O1_Rewrite,
      O2_Physical,
      O3_DPhypCBO,
      O4_Cascades,
      O5_Vectorized,
      O6_LateMat,
      O7_HolisticFusion,
      O8_CompiledPipeline,
    ] {
    let r = db7.query_with_level(sql_text, lv)
    assert_true(@types.results_equiv(r0, r, ordered~))
  }
  r0
}

///|
fn r10_like_query_err_at(
  db : @sqlopt.Database,
  sql_text : String,
  lv : @plan.OptLevel,
) -> String {
  try {
    let _ = db.query_with_level(sql_text, lv)
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10_like_assert_err_all(
  db0 : @sqlopt.Database,
  db7 : @sqlopt.Database,
  sql_text : String,
  expected_substr : String,
) -> Unit raise {
  let levels : Array[@plan.OptLevel] = [
    @plan.OptLevel::O0_Baseline,
    O1_Rewrite,
    O2_Physical,
    O3_DPhypCBO,
    O4_Cascades,
    O5_Vectorized,
    O6_LateMat,
    O7_HolisticFusion,
    O8_CompiledPipeline,
  ]
  for lv in levels {
    let e0 = r10_like_query_err_at(db0, sql_text, lv)
    assert_true(e0.contains(expected_substr))
    let e7 = r10_like_query_err_at(db7, sql_text, lv)
    assert_true(e7.contains(expected_substr))
  }
}

///|
fn r10_like_assert_o7_o8_work(
  db : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> Unit raise {
  let r7 = db.query_with_level(sql_text, @plan.OptLevel::O7_HolisticFusion)
  let r8 = db.query_with_level(sql_text, @plan.OptLevel::O8_CompiledPipeline)
  assert_true(@types.results_equiv(r7, r8, ordered~))
  assert_eq(r7.stats.total_work(), r8.stats.total_work())
  assert_eq(r7.stats.logical_work(), r8.stats.logical_work())
}

///|
fn r10_like_setup() -> (@sqlopt.Database, @sqlopt.Database) raise {
  let db0 = @sqlopt.Database::new(level=@plan.OptLevel::O0_Baseline)
  let db7 = @sqlopt.Database::new(level=@plan.OptLevel::O7_HolisticFusion)
  let ffff = "\u{FFFF}"
  let script = (
      #|CREATE TABLE adv_like (id INT NOT NULL, s TEXT);
      #|INSERT INTO adv_like VALUES
      #|  (1,'abc'),(2,'abcd'),(3,'ab'),(4,'ABC'),(5,NULL),(6,'a_c'),(7,'a%c'),(8,''),
      #|  (9,'ab%'),(10,'ab_'),(11,'abacus'),(12,'abz'),(13,'aBc'),(14,'zzz');
      #|CREATE TABLE like_edge (id INT NOT NULL, s TEXT);
      #|INSERT INTO like_edge VALUES
      #|  (1, 'a\'), (2, 'a\x'), (3, 'a'), (4, 'a\X'), (5, 'a\\'), (6, 'a]'), (7, 'b\');
      #|CREATE TABLE like_edge_clust (s TEXT NOT NULL);
      #|INSERT INTO like_edge_clust VALUES
      #|  ('a'), ('a\'), ('a\X'), ('a\\'), ('a\x'), ('a]'), ('b');
      #|CREATE TABLE like_clust (s TEXT NOT NULL, v INT);
      #|INSERT INTO like_clust VALUES ('a',1),('ab',2),('abc',3),('b',4),('ba',5),('c',6);
      #|CREATE TABLE like_unclust (s TEXT, v INT);
      #|INSERT INTO like_unclust VALUES ('c',1),('a',2),('ba',3),('b',4),('ab',5),('abc',6);
      #|CREATE TABLE like_nullclust (s TEXT, v INT);
      #|INSERT INTO like_nullclust VALUES ('a',1),('ab',2),('b',3),('ba',4),(NULL,5);
      #|CREATE TABLE like_int (id INT NOT NULL, n INT);
      #|INSERT INTO like_int VALUES (1, 10), (2, 20), (3, NULL);
      #|CREATE TABLE like_l (id INT NOT NULL, s TEXT);
      #|CREATE TABLE like_r (id INT NOT NULL, s TEXT);
      #|INSERT INTO like_l VALUES (1,'ab'),(2,'a_c'),(3,'zzz'),(4,NULL);
      #|INSERT INTO like_r VALUES (10,'abc'),(11,'ABC'),(12,'b'),(13,NULL);
      #|CREATE TABLE like_pat (id INT NOT NULL, s TEXT, pat TEXT);
      #|INSERT INTO like_pat VALUES
      #|  (1,'abc','ab%'),(2,'abc','a_c'),(3,'ABC','ab%'),(4,NULL,'a%'),(5,'','%');
      #|CREATE TABLE like_emoji (id INT NOT NULL, s TEXT);
      #|INSERT INTO like_emoji VALUES (1,'😀'),(2,'😀x'),(3,'😁'),(4,'a');
    ) +
    (
      "\nCREATE TABLE like_ffff (id INT NOT NULL, s TEXT);\n" +
      "INSERT INTO like_ffff VALUES (1, 'a'), (2, '" +
      ffff +
      "'), (3, '" +
      ffff +
      "x'), (4, 'b'), (5, 'a" +
      ffff +
      "'), (6, 'a" +
      ffff +
      "x');\n" +
      "ANALYZE;\n"
    )
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  (db0, db7)
}

///|
test "Round 10: LIKE prefix basic range rewrite (A140) and NULL projection" {
  let (db0, db7) = r10_like_setup()

  let q140 = "SELECT id, s FROM adv_like WHERE s LIKE 'ab%' ORDER BY id ASC"
  let r140 = r10_like_assert_equiv_all(db0, db7, q140, ordered=true)
  r10_like_assert_ids(r140, [1, 2, 3, 9, 10, 11, 12])
  assert_eq(r10_like_as_str(r140.rows[0][1]), "abc")
  assert_eq(r10_like_as_str(r140.rows[2][1]), "ab")

  // Prefix rewrite appears in the logical plan as `>=` / `<`, not `LIKE`.
  let exp = db7.explain(q140, level=@plan.OptLevel::O1_Rewrite)
  assert_true(exp.contains(">="))
  assert_true(exp.contains("<"))
  assert_true(!exp.contains("LIKE"))

  // NULL row is filtered in WHERE; projection yields NULL for NULL input.
  let q_proj = "SELECT id, s LIKE 'ab%' AS m FROM adv_like ORDER BY id ASC"
  let r_proj = r10_like_assert_equiv_all(db0, db7, q_proj, ordered=true)
  assert_eq(r_proj.rows.length(), 14)
  assert_true(r_proj.rows[4][1] is Null)
  assert_true(r10_like_as_bool(r_proj.rows[0][1]))
  assert_true(!r10_like_as_bool(r_proj.rows[3][1]))

  let q_null_lit = "SELECT NULL LIKE 'abc%' AS m"
  let r_null_lit = r10_like_assert_equiv_all(db0, db7, q_null_lit, ordered=true)
  assert_eq(r_null_lit.rows.length(), 1)
  assert_true(r_null_lit.rows[0][0] is Null)
}

///|
test "Round 10: LIKE prefix is case-sensitive" {
  let (db0, db7) = r10_like_setup()

  let r_upper = r10_like_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM adv_like WHERE s LIKE 'ABC%' ORDER BY id ASC",
    ordered=true,
  )
  r10_like_assert_ids(r_upper, [4])

  let r_lower = r10_like_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM adv_like WHERE s LIKE 'a%' ORDER BY id ASC",
    ordered=true,
  )
  r10_like_assert_ids(r_lower, [1, 2, 3, 6, 7, 9, 10, 11, 12, 13])

  let r_a = r10_like_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM adv_like WHERE s LIKE 'A%' ORDER BY id ASC",
    ordered=true,
  )
  r10_like_assert_ids(r_a, [4])

  let r_ab_upper = r10_like_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM adv_like WHERE s LIKE 'AB%' ORDER BY id ASC",
    ordered=true,
  )
  r10_like_assert_ids(r_ab_upper, [4])
}

///|
test "Round 10: LIKE backslash is literal (no ESCAPE) and underscore falls back" {
  let (db0, db7) = r10_like_setup()

  // `'a\%'`: prefix is `a\` (0x5C), successor is `a]` (0x5D).
  let q_bs = "SELECT id FROM like_edge WHERE s LIKE 'a\\%' ORDER BY id ASC"
  let r_bs = r10_like_assert_equiv_all(db0, db7, q_bs, ordered=true)
  r10_like_assert_ids(r_bs, [1, 2, 4, 5])
  let exp_bs = db7.explain(q_bs, level=@plan.OptLevel::O1_Rewrite)
  assert_true(exp_bs.contains(">="))
  assert_true(exp_bs.contains("<"))
  assert_true(!exp_bs.contains("LIKE"))

  // `'a\_%'` contains `_`: not rewritten, `_` matches one char after `a\`.
  let q_us = "SELECT id FROM like_edge WHERE s LIKE 'a\\_%' ORDER BY id ASC"
  let r_us = r10_like_assert_equiv_all(db0, db7, q_us, ordered=true)
  r10_like_assert_ids(r_us, [2, 4, 5])
  let exp_us = db7.explain(q_us, level=@plan.OptLevel::O1_Rewrite)
  assert_true(exp_us.contains("LIKE"))
  assert_true(!exp_us.contains(">="))

  // `'a\\%'` (two backslashes): prefix is `a\\`, successor is `a\]`.
  let q_bs2 = "SELECT id FROM like_edge WHERE s LIKE 'a\\\\%' ORDER BY id ASC"
  let r_bs2 = r10_like_assert_equiv_all(db0, db7, q_bs2, ordered=true)
  r10_like_assert_ids(r_bs2, [5])
  let exp_bs2 = db7.explain(q_bs2, level=@plan.OptLevel::O1_Rewrite)
  assert_true(exp_bs2.contains(">="))
  assert_true(!exp_bs2.contains("LIKE"))

  // Clustered backslash table: rewritten prefix absorbs into RangeScan,
  // underscore fallback stays a generic LIKE filter.
  let q_bs_clust = "SELECT s FROM like_edge_clust WHERE s LIKE 'a\\%' ORDER BY s ASC"
  let r_bs_clust = r10_like_assert_equiv_all(db0, db7, q_bs_clust, ordered=true)
  assert_eq(r_bs_clust.rows.length(), 4)
  let exp_bs_clust = db7.explain(q_bs_clust, level=@plan.OptLevel::O4_Cascades)
  assert_true(exp_bs_clust.contains("RangeScan"))
  let q_us_clust = "SELECT s FROM like_edge_clust WHERE s LIKE 'a\\_%' ORDER BY s ASC"
  let r_us_clust = r10_like_assert_equiv_all(db0, db7, q_us_clust, ordered=true)
  assert_eq(r_us_clust.rows.length(), 3)
  let exp_us_clust = db7.explain(q_us_clust, level=@plan.OptLevel::O4_Cascades)
  assert_true(!exp_us_clust.contains("RangeScan"))
}

///|
test "Round 10: LIKE empty prefix, pure percent, empty pattern and repeated percent" {
  let (db0, db7) = r10_like_setup()

  let q_pct = "SELECT id FROM adv_like WHERE s LIKE '%' ORDER BY id ASC"
  let r_pct = r10_like_assert_equiv_all(db0, db7, q_pct, ordered=true)
  r10_like_assert_ids(r_pct, [1, 2, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14])
  let exp_pct = db7.explain(q_pct, level=@plan.OptLevel::O1_Rewrite)
  assert_true(exp_pct.contains("LIKE"))
  assert_true(!exp_pct.contains(">="))

  let q_pct3 = "SELECT id FROM adv_like WHERE s LIKE '%%%' ORDER BY id ASC"
  let r_pct3 = r10_like_assert_equiv_all(db0, db7, q_pct3, ordered=true)
  r10_like_assert_ids(r_pct3, [1, 2, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14])

  let q_empty = "SELECT id FROM adv_like WHERE s LIKE '' ORDER BY id ASC"
  let r_empty = r10_like_assert_equiv_all(db0, db7, q_empty, ordered=true)
  r10_like_assert_ids(r_empty, [8])
  let exp_empty = db7.explain(q_empty, level=@plan.OptLevel::O1_Rewrite)
  assert_true(exp_empty.contains("LIKE"))

  let q_multi = "SELECT id FROM adv_like WHERE s LIKE 'abc%%' ORDER BY id ASC"
  let r_multi = r10_like_assert_equiv_all(db0, db7, q_multi, ordered=true)
  r10_like_assert_ids(r_multi, [1, 2])
  let exp_multi = db7.explain(q_multi, level=@plan.OptLevel::O1_Rewrite)
  assert_true(exp_multi.contains(">="))
  assert_true(!exp_multi.contains("LIKE"))
}

///|
test "Round 10: non-prefix LIKE patterns fall back and exact LIKE is not rewritten" {
  let (db0, db7) = r10_like_setup()

  let patterns = [
    "%abc", "a%b", "a_b%", "Part_1%", "abc", "a%_", "%", "a_c", "ab_",
  ]
  for pat in patterns {
    let sql_text = "SELECT id FROM adv_like WHERE s LIKE '" +
      pat +
      "' ORDER BY id ASC"
    let _ = r10_like_assert_equiv_all(db0, db7, sql_text, ordered=true)
    let exp = db7.explain(sql_text, level=@plan.OptLevel::O1_Rewrite)
    assert_true(exp.contains("LIKE"))
    assert_true(!exp.contains(">="))
  }

  // A142: non-prefix fallback + case + empty pattern.
  let q142 = "SELECT id, s FROM adv_like WHERE s LIKE 'a_c' OR s LIKE 'a%c' OR s LIKE 'A%' OR s LIKE '' ORDER BY id ASC"
  let r142 = r10_like_assert_equiv_all(db0, db7, q142, ordered=true)
  r10_like_assert_ids(r142, [1, 4, 6, 7, 8, 13])

  // A143: exact LIKE + underscore wildcard fallback.
  let q143 = "SELECT id, s FROM adv_like WHERE s LIKE 'ab' OR s LIKE 'ab_' ORDER BY id ASC"
  let r143 = r10_like_assert_equiv_all(db0, db7, q143, ordered=true)
  r10_like_assert_ids(r143, [1, 3, 9, 10, 12])
}

///|
test "Round 10: like_prefix_successor UTF-16 code-unit carry and 0xFFFF boundary" {
  assert_eq(@optimizer.like_prefix_successor("ab"), Some("ac"))
  assert_eq(@optimizer.like_prefix_successor("a"), Some("b"))
  assert_eq(@optimizer.like_prefix_successor("z"), Some("{"))
  assert_eq(@optimizer.like_prefix_successor("a\\"), Some("a]"))
  assert_eq(@optimizer.like_prefix_successor("a\u{FFFF}"), Some("b"))
  assert_eq(@optimizer.like_prefix_successor("a\u{FFFF}\u{FFFF}"), Some("b"))
  assert_eq(@optimizer.like_prefix_successor("\u{FFFF}"), None)
  assert_eq(@optimizer.like_prefix_successor("\u{FFFF}\u{FFFF}"), None)
  assert_eq(@optimizer.like_prefix_successor(""), None)
  assert_eq(@optimizer.like_prefix_successor("😀"), Some("😁"))

  // Supplementary max code point: UTF-16 successor is DBFF E000 (truncates DFFF).
  let max_cp = "a\u{10FFFF}"
  match @optimizer.like_prefix_successor(max_cp) {
    Some(succ) => {
      assert_true(max_cp.lexical_compare(succ) < 0)
      let units = succ.code_units()
      assert_eq(units.length(), 3)
      assert_eq(units[0].to_int(), 0x61)
      assert_eq(units[1].to_int(), 0xDBFF)
      assert_eq(units[2].to_int(), 0xE000)
    }
    None => fail("Expected successor for U+10FFFF prefix")
  }

  // Pattern extraction boundaries.
  assert_eq(@optimizer.like_prefix_of_pattern("ab%"), Some("ab"))
  assert_eq(@optimizer.like_prefix_of_pattern("abc%%"), Some("abc"))
  assert_eq(@optimizer.like_prefix_of_pattern("a\\%"), Some("a\\"))
  assert_eq(@optimizer.like_prefix_of_pattern("a\\\\%"), Some("a\\\\"))
  assert_eq(@optimizer.like_prefix_of_pattern("%"), None)
  assert_eq(@optimizer.like_prefix_of_pattern("%%%"), None)
  assert_eq(@optimizer.like_prefix_of_pattern(""), None)
  assert_eq(@optimizer.like_prefix_of_pattern("abc"), None)
  assert_eq(@optimizer.like_prefix_of_pattern("a_c%"), None)
  assert_eq(@optimizer.like_prefix_of_pattern("a%c"), None)
  assert_eq(@optimizer.like_prefix_of_pattern("ab_%"), None)
  assert_eq(@optimizer.like_prefix_of_pattern("a\\_%"), None)
  assert_eq(@optimizer.like_prefix_of_pattern("a%_"), None)
  assert_eq(@optimizer.like_prefix_of_pattern("%abc"), None)
}

///|
test "Round 10: LIKE prefix range equivalence at 0xFFFF and supplementary boundaries" {
  let (db0, db7) = r10_like_setup()
  let ffff = "\u{FFFF}"

  // Prefix all-0xFFFF: no upper bound, only `>= prefix`.
  let q_ffff = "SELECT id FROM like_ffff WHERE s LIKE '" +
    ffff +
    "%' ORDER BY id ASC"
  let r_ffff = r10_like_assert_equiv_all(db0, db7, q_ffff, ordered=true)
  r10_like_assert_ids(r_ffff, [2, 3])
  let exp_ffff = db7.explain(q_ffff, level=@plan.OptLevel::O1_Rewrite)
  assert_true(exp_ffff.contains(">="))
  assert_true(!exp_ffff.contains("LIKE"))

  // Prefix `a` + 0xFFFF: successor is `b`, so only `a<FFFF>` and `a<FFFF>x` match.
  let q_affff = "SELECT id FROM like_ffff WHERE s LIKE 'a" +
    ffff +
    "%' ORDER BY id ASC"
  let r_affff = r10_like_assert_equiv_all(db0, db7, q_affff, ordered=true)
  r10_like_assert_ids(r_affff, [5, 6])
  let exp_affff = db7.explain(q_affff, level=@plan.OptLevel::O1_Rewrite)
  assert_true(exp_affff.contains(">="))
  assert_true(exp_affff.contains("<"))

  // Supplementary surrogate pair: `😀%` matches U+1F600 prefix only, not `😁`.
  let q_emoji = "SELECT id FROM like_emoji WHERE s LIKE '😀%' ORDER BY id ASC"
  let r_emoji = r10_like_assert_equiv_all(db0, db7, q_emoji, ordered=true)
  r10_like_assert_ids(r_emoji, [1, 2])
  let exp_emoji = db7.explain(q_emoji, level=@plan.OptLevel::O1_Rewrite)
  assert_true(exp_emoji.contains(">="))
  assert_true(!exp_emoji.contains("LIKE"))

  // Direct semantic check of the range equivalence over UTF-16 edge strings.
  let prefixes = [
    "ab", "a\\", "a\u{FFFF}", "\u{FFFF}", "😀", "a\u{10FFFF}", "a\u{10FFFF}",
  ]
  let samples = [
    "", "a", "ab", "abc", "a\\", "a\\x", "a\u{FFFF}", "a\u{FFFF}x", "\u{FFFF}", "\u{FFFF}a",
    "b", "😀", "😀x", "😁", "a\u{10FFFF}", "a\u{10FFFF}x", "a\u{E000}", "a\u{D7FF}",
  ]
  for prefix in prefixes {
    let pat = prefix + "%"
    let succ = @optimizer.like_prefix_successor(prefix)
    for s in samples {
      let like_ok = @plan.match_like(s, pat)
      let ge_ok = match
        @types.sql_compare(@types.Value::Str(s), @types.Value::Str(prefix)) {
        Some(c) => c >= 0
        None => false
      }
      let lt_ok = match succ {
        Some(sv) =>
          match
            @types.sql_compare(@types.Value::Str(s), @types.Value::Str(sv)) {
            Some(c) => c < 0
            None => false
          }
        None => true
      }
      assert_eq(like_ok, ge_ok && lt_ok)
    }
  }
}

///|
test "Round 10: clustered string column absorbs LIKE range into RangeScan" {
  let (db0, db7) = r10_like_setup()

  let q_clust = "SELECT s, v FROM like_clust WHERE s LIKE 'b%' ORDER BY s ASC"
  let r_clust = r10_like_assert_equiv_all(db0, db7, q_clust, ordered=true)
  assert_eq(r_clust.rows.length(), 2)
  assert_eq(r10_like_as_str(r_clust.rows[0][0]), "b")
  assert_eq(r10_like_as_str(r_clust.rows[1][0]), "ba")

  let exp_o4 = db7.explain(q_clust, level=@plan.OptLevel::O4_Cascades)
  assert_true(exp_o4.contains("RangeScan"))
  let exp_o7 = db7.explain(q_clust, level=@plan.OptLevel::O7_HolisticFusion)
  assert_true(exp_o7.contains(">="))
  assert_true(exp_o7.contains("<"))
  assert_true(!exp_o7.contains("LIKE"))

  // Non-clustered (unsorted) column: results equal, no RangeScan absorption.
  let q_unclust = "SELECT s, v FROM like_unclust WHERE s LIKE 'b%' ORDER BY s ASC"
  let r_unclust = r10_like_assert_equiv_all(db0, db7, q_unclust, ordered=true)
  assert_eq(r_unclust.rows.length(), 2)
  let exp_unclust = db7.explain(q_unclust, level=@plan.OptLevel::O4_Cascades)
  assert_true(!exp_unclust.contains("RangeScan"))

  // Sorted but nullable column: `null_count > 0` prevents clustered absorption.
  let q_nullclust = "SELECT s, v FROM like_nullclust WHERE s LIKE 'b%' ORDER BY s ASC"
  let r_nullclust = r10_like_assert_equiv_all(
    db0,
    db7,
    q_nullclust,
    ordered=true,
  )
  assert_eq(r_nullclust.rows.length(), 2)
  let exp_nullclust = db7.explain(
    q_nullclust,
    level=@plan.OptLevel::O4_Cascades,
  )
  assert_true(!exp_nullclust.contains("RangeScan"))
}

///|
test "Round 10: nullable string column NULL filtering and IS NULL combinations" {
  let (db0, db7) = r10_like_setup()

  let q_where = "SELECT id FROM adv_like WHERE s LIKE 'a%' ORDER BY id ASC"
  let r_where = r10_like_assert_equiv_all(db0, db7, q_where, ordered=true)
  r10_like_assert_ids(r_where, [1, 2, 3, 6, 7, 9, 10, 11, 12, 13])

  let q_or_null = "SELECT id FROM adv_like WHERE s LIKE 'a%' OR s IS NULL ORDER BY id ASC"
  let r_or_null = r10_like_assert_equiv_all(db0, db7, q_or_null, ordered=true)
  r10_like_assert_ids(r_or_null, [1, 2, 3, 5, 6, 7, 9, 10, 11, 12, 13])

  let q_and_null = "SELECT id FROM adv_like WHERE s IS NULL AND s LIKE 'a%' ORDER BY id ASC"
  let r_and_null = r10_like_assert_equiv_all(db0, db7, q_and_null, ordered=true)
  r10_like_assert_ids(r_and_null, [])

  let q_proj_null = "SELECT id, s LIKE 'a%' AS m FROM adv_like WHERE s IS NULL ORDER BY id ASC"
  let r_proj_null = r10_like_assert_equiv_all(
    db0,
    db7,
    q_proj_null,
    ordered=true,
  )
  assert_eq(r_proj_null.rows.length(), 1)
  assert_eq(r10_like_as_int(r_proj_null.rows[0][0]), 5)
  assert_true(r_proj_null.rows[0][1] is Null)
}

///|
test "Round 10: non-string columns preserve LIKE ExecError and TNull schema is not rewritten" {
  let (db0, db7) = r10_like_setup()

  let q_int = "SELECT id FROM like_int WHERE n LIKE '1%' ORDER BY id ASC"
  r10_like_assert_err_all(db0, db7, q_int, "LIKE requires string operands")

  let q_int_proj = "SELECT n LIKE '1%' AS m FROM like_int ORDER BY id ASC"
  r10_like_assert_err_all(db0, db7, q_int_proj, "LIKE requires string operands")

  // Derived TNull column: no rewrite, NULL LIKE returns NULL.
  let q_tnull = "SELECT * FROM (SELECT NULL AS x FROM adv_like) t WHERE x LIKE 'a%'"
  let r_tnull = r10_like_assert_equiv_all(db0, db7, q_tnull, ordered=true)
  assert_eq(r_tnull.rows.length(), 0)

  // Direct plan test: TNull / TInt / TStr schema handling and NOT LIKE guard.
  let cid = @plan.ColId::{ id: 0, }
  let mk_cols = fn(t : @types.DataType) -> Array[@plan.ColMeta] {
    [
      {
        col_id: cid,
        rel_id: 0,
        table_alias: "t",
        base_table: "t",
        base_col: "x",
        name: "x",
        col_type: t,
        nullable: true,
      },
    ]
  }
  let like_pred = @plan.BExpr::Binary(
    op=@sql.BinOp::Like,
    @plan.BExpr::Col(cid),
    @plan.BExpr::Lit(@types.Value::Str("a%")),
  )
  let mk_plan = fn(
    t : @types.DataType,
    pred : @plan.BExpr,
  ) -> @plan.LogicalPlan {
    let cols = mk_cols(t)
    @plan.LogicalPlan::LFilter(
      input=@plan.LogicalPlan::LSingleRow(out_cols=cols),
      pred~,
      out_cols=cols,
    )
  }
  let rw_tnull = @optimizer.rewrite_like_prefix_plan(
    mk_plan(@types.DataType::TNull, like_pred),
  )
  match rw_tnull {
    @plan.LogicalPlan::LFilter(pred=rp, ..) =>
      assert_true(rp is @plan.BExpr::Binary(op=@sql.BinOp::Like, _, _))
    _ => fail("Expected LFilter")
  }
  let rw_tint = @optimizer.rewrite_like_prefix_plan(
    mk_plan(@types.DataType::TInt, like_pred),
  )
  match rw_tint {
    @plan.LogicalPlan::LFilter(pred=rp, ..) =>
      assert_true(rp is @plan.BExpr::Binary(op=@sql.BinOp::Like, _, _))
    _ => fail("Expected LFilter")
  }
  let rw_tstr = @optimizer.rewrite_like_prefix_plan(
    mk_plan(@types.DataType::TStr, like_pred),
  )
  match rw_tstr {
    @plan.LogicalPlan::LFilter(pred=rp, ..) =>
      match rp {
        @plan.BExpr::Binary(op=@sql.BinOp::And, l, r) => {
          assert_true(l is @plan.BExpr::Binary(op=@sql.BinOp::Ge, _, _))
          assert_true(r is @plan.BExpr::Binary(op=@sql.BinOp::Lt, _, _))
        }
        _ => fail("Expected rewritten AND(Ge, Lt)")
      }
    _ => fail("Expected LFilter")
  }
  let not_like = @plan.BExpr::Unary(op=@sql.UnaryOp::Not, like_pred)
  let rw_not = @optimizer.rewrite_like_prefix_plan(
    mk_plan(@types.DataType::TStr, not_like),
  )
  match rw_not {
    @plan.LogicalPlan::LFilter(pred=rp, ..) =>
      assert_true(rp is @plan.BExpr::Unary(op=@sql.UnaryOp::Not, _))
    _ => fail("Expected LFilter")
  }
}

///|
test "Round 10: non-constant LIKE patterns and LIKE NULL / LIKE 1 fallback" {
  let (db0, db7) = r10_like_setup()

  let q_col = "SELECT id FROM like_pat WHERE s LIKE pat ORDER BY id ASC"
  let r_col = r10_like_assert_equiv_all(db0, db7, q_col, ordered=true)
  r10_like_assert_ids(r_col, [1, 2, 5])
  let exp_col = db7.explain(q_col, level=@plan.OptLevel::O1_Rewrite)
  assert_true(exp_col.contains("LIKE"))

  let q_null = "SELECT id, s LIKE NULL AS m FROM adv_like ORDER BY id ASC"
  let r_null = r10_like_assert_equiv_all(db0, db7, q_null, ordered=true)
  assert_eq(r_null.rows.length(), 14)
  for row in r_null.rows {
    assert_true(row[1] is Null)
  }

  let q_like_int = "SELECT id FROM adv_like WHERE s LIKE 1 ORDER BY id ASC"
  r10_like_assert_err_all(db0, db7, q_like_int, "LIKE requires string operands")

  // Expression lhs (division by zero) keeps original error evaluation order.
  let q_expr_lhs = "SELECT id FROM like_int WHERE (n / 0) LIKE '1%' ORDER BY id ASC"
  r10_like_assert_err_all(db0, db7, q_expr_lhs, "Division by zero")
}

///|
test "Round 10: NOT LIKE preserves 3VL UNKNOWN for NULL (A141)" {
  let (db0, db7) = r10_like_setup()

  let q141 =
    #|SELECT id,
    #|  CASE
    #|    WHEN s NOT LIKE 'ab%' THEN 'T'
    #|    WHEN NOT (s NOT LIKE 'ab%') THEN 'F'
    #|    ELSE 'U'
    #|  END AS tri
    #|FROM adv_like ORDER BY id ASC
  let r141 = r10_like_assert_equiv_all(db0, db7, q141, ordered=true)
  assert_eq(r141.rows.length(), 14)
  let expected_tri = [
    "F", "F", "F", "T", "U", "T", "T", "T", "F", "F", "F", "F", "T", "T",
  ]
  for i in 0..<14 {
    assert_eq(r10_like_as_str(r141.rows[i][1]), expected_tri[i])
  }

  let q_not_where = "SELECT id FROM adv_like WHERE s NOT LIKE 'ab%' ORDER BY id ASC"
  let r_not_where = r10_like_assert_equiv_all(
    db0,
    db7,
    q_not_where,
    ordered=true,
  )
  r10_like_assert_ids(r_not_where, [4, 6, 7, 8, 13, 14])
  let exp_not = db7.explain(q_not_where, level=@plan.OptLevel::O1_Rewrite)
  assert_true(exp_not.contains("LIKE"))
  assert_true(!exp_not.contains(">="))

  let q_not_paren = "SELECT id FROM adv_like WHERE NOT (s LIKE 'ab%') ORDER BY id ASC"
  let r_not_paren = r10_like_assert_equiv_all(
    db0,
    db7,
    q_not_paren,
    ordered=true,
  )
  r10_like_assert_ids(r_not_paren, [4, 6, 7, 8, 13, 14])

  let q_not_proj = "SELECT id, s NOT LIKE 'ab%' AS m FROM adv_like WHERE s IS NULL ORDER BY id ASC"
  let r_not_proj = r10_like_assert_equiv_all(db0, db7, q_not_proj, ordered=true)
  assert_eq(r_not_proj.rows.length(), 1)
  assert_true(r_not_proj.rows[0][1] is Null)
}

///|
test "Round 10: LIKE in JOIN ON, LEFT JOIN, HAVING and OR/AND combinations" {
  let (db0, db7) = r10_like_setup()

  let q_join = "SELECT l.id, r.id FROM like_l l JOIN like_r r ON l.s LIKE 'a%' AND r.s LIKE 'A%' ORDER BY l.id ASC, r.id ASC"
  let r_join = r10_like_assert_equiv_all(db0, db7, q_join, ordered=true)
  assert_eq(r_join.rows.length(), 2)
  assert_eq(r10_like_as_int(r_join.rows[0][0]), 1)
  assert_eq(r10_like_as_int(r_join.rows[0][1]), 11)
  assert_eq(r10_like_as_int(r_join.rows[1][0]), 2)
  assert_eq(r10_like_as_int(r_join.rows[1][1]), 11)

  let q_left = "SELECT l.id, r.id FROM like_l l LEFT JOIN like_r r ON l.id = 3 AND r.s LIKE 'b%' ORDER BY l.id ASC, r.id ASC"
  let r_left = r10_like_assert_equiv_all(db0, db7, q_left, ordered=true)
  assert_eq(r_left.rows.length(), 4)
  assert_eq(r10_like_as_int(r_left.rows[0][0]), 1)
  assert_true(r_left.rows[0][1] is Null)
  assert_eq(r10_like_as_int(r_left.rows[2][0]), 3)
  assert_eq(r10_like_as_int(r_left.rows[2][1]), 12)

  let q_having = "SELECT s, COUNT(*) AS c FROM adv_like GROUP BY s HAVING s LIKE 'ab%' ORDER BY s ASC"
  let r_having = r10_like_assert_equiv_all(db0, db7, q_having, ordered=true)
  assert_eq(r_having.rows.length(), 7)

  let q_or = "SELECT id FROM adv_like WHERE s LIKE 'ab%' OR s LIKE 'A%' ORDER BY id ASC"
  let r_or = r10_like_assert_equiv_all(db0, db7, q_or, ordered=true)
  r10_like_assert_ids(r_or, [1, 2, 3, 4, 9, 10, 11, 12])

  let q_case = "SELECT id, CASE WHEN s LIKE 'ab%' THEN 1 ELSE 0 END AS f FROM adv_like ORDER BY id ASC"
  let r_case = r10_like_assert_equiv_all(db0, db7, q_case, ordered=true)
  assert_eq(r_case.rows.length(), 14)
  assert_eq(r10_like_as_int(r_case.rows[0][1]), 1)
  assert_eq(r10_like_as_int(r_case.rows[3][1]), 0)
  assert_eq(r10_like_as_int(r_case.rows[4][1]), 0)
}

///|
test "Round 10: LIKE prefix O7 === O8 work equality and EXPLAIN labels" {
  let (db0, db7) = r10_like_setup()
  let queries = [
    "SELECT id, s FROM adv_like WHERE s LIKE 'ab%' ORDER BY id ASC", "SELECT id FROM adv_like WHERE s LIKE 'a%' OR s IS NULL ORDER BY id ASC",
    "SELECT id FROM adv_like WHERE s LIKE 'a_c' OR s LIKE 'a%c' ORDER BY id ASC",
    "SELECT id FROM adv_like WHERE s NOT LIKE 'ab%' ORDER BY id ASC", "SELECT s, v FROM like_clust WHERE s LIKE 'b%' ORDER BY s ASC",
    "SELECT s, v FROM like_unclust WHERE s LIKE 'b%' ORDER BY s ASC", "SELECT l.id, r.id FROM like_l l LEFT JOIN like_r r ON r.s LIKE 'b%' ORDER BY l.id ASC, r.id ASC",
  ]
  for q in queries {
    r10_like_assert_o7_o8_work(db7, q, ordered=true)
    let exp7 = db7.explain(q, level=@plan.OptLevel::O7_HolisticFusion)
    let exp8 = db7.explain(q, level=@plan.OptLevel::O8_CompiledPipeline)
    assert_true(exp7.contains("HolisticPushPipeline"))
    assert_true(exp8.contains("CompiledPipeline"))
    assert_true(!exp7.contains("LikeRange"))
    assert_true(!exp8.contains("LikeRange"))
  }

  // Sanity: O0 reference still matches O7/O8 for the same sweep.
  for q in queries {
    let _ = r10_like_assert_equiv_all(db0, db7, q, ordered=true)
  }
}
