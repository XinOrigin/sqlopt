///|
/// Round 10 (`R10-3`): `IS NULL` / `IS NOT NULL` Valid-Bitmap Index Probe.
/// Covers A144–A147, `has_nulls=false`, all-NULL columns, 64-row word boundaries and
/// padding, NaN / empty-string / boolean columns, multi-predicate / OR / projection /
/// HAVING, `= NULL` vs `IS NULL`, clustered columns with NULL, LEFT JOIN anti-join
/// semantics and `NullAbs` promotion, O0..O8 equivalence, and O7==O8 work equality.

///|
fn r10_isnull_assert_equiv_all(
  db0 : @sqlopt.Database,
  db7 : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db0.query_with_level(sql_text, O0_Baseline)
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
fn r10_isnull_assert_o7_o8_work(
  db : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> Unit raise {
  let r7 = db.query_with_level(sql_text, O7_HolisticFusion)
  let r8 = db.query_with_level(sql_text, O8_CompiledPipeline)
  assert_true(@types.results_equiv(r7, r8, ordered~))
  assert_eq(r7.stats.total_work(), r8.stats.total_work())
  assert_eq(r7.stats.logical_work(), r8.stats.logical_work())
}

///|
fn r10_isnull_assert_row_ids(
  res : @types.QueryResult,
  expected : Array[Int32],
) -> Unit raise {
  assert_eq(res.rows.length(), expected.length())
  for i in 0..<expected.length() {
    assert_true(@types.value_equiv(res.rows[i][0], Int(expected[i])))
  }
}

///|
fn r10_isnull_assert_scan_stats(
  db : @sqlopt.Database,
  sql_text : String,
  level : @plan.OptLevel,
  rows_scanned : Int32,
  logical_rows_scanned : Int32,
) -> Unit raise {
  let r = db.query_with_level(sql_text, level)
  assert_eq(r.stats.rows_scanned, rows_scanned)
  assert_eq(r.stats.logical_rows_scanned, logical_rows_scanned)
}

///|
fn r10_isnull_assert_null_count(
  db : @sqlopt.Database,
  table : String,
  col : String,
  expected : Int32,
) -> Unit raise {
  match db.stats.get_col_stats(table, col) {
    Some(cs) => assert_eq(cs.null_count, expected)
    None => fail("Missing stats for " + table + "." + col)
  }
}

///|
fn r10_isnull_big_script() -> String {
  let sb = StringBuilder()
  sb.write_string(
    "CREATE TABLE isn_130 (id INT NOT NULL, v INT);\nINSERT INTO isn_130 VALUES ",
  )
  for i in 0..<130 {
    if i > 0 {
      sb.write_string(",")
    }
    let is_null = i == 0 || i == 63 || i == 64 || i == 65 || i == 129
    sb.write_string("(" + i.to_string() + ",")
    if is_null {
      sb.write_string("NULL")
    } else {
      sb.write_string((i * 10).to_string())
    }
    sb.write_string(")")
  }
  sb.write_string(
    ";\nCREATE TABLE isn_clustered (id INT NOT NULL, k INT);\nINSERT INTO isn_clustered VALUES ",
  )
  for i in 0..<100 {
    if i > 0 {
      sb.write_string(",")
    }
    sb.write_string("(" + i.to_string() + ",")
    if i == 50 {
      sb.write_string("NULL")
    } else {
      sb.write_string(i.to_string())
    }
    sb.write_string(")")
  }
  sb.write_string(";\n")
  sb.to_string()
}

///|
fn r10_isnull_add_nan(db : @sqlopt.Database) -> Unit raise {
  let t = db.catalog.create_table("isn_nan", [
    { name: "id", col_type: TInt, nullable: false, },
    { name: "f", col_type: TFloat, nullable: true, },
  ])
  let nan = 0.0 / 0.0
  t.insert_row([Int(1), Float(1.5)])
  t.insert_row([Int(2), Null])
  t.insert_row([Int(3), Float(nan)])
  t.insert_row([Int(4), Float(-2.0)])
  t.insert_row([Int(5), Null])
  db.analyze_all()
}

///|
fn r10_isnull_add_tnull(db : @sqlopt.Database) -> Unit raise {
  let t = db.catalog.create_table("isn_tnull", [
    { name: "id", col_type: TInt, nullable: false, },
    { name: "x", col_type: TNull, nullable: true, },
  ])
  t.insert_row([Int(1), Str("a")])
  t.insert_row([Int(2), Null])
  t.insert_row([Int(3), Str("")])
  t.insert_row([Int(4), Null])
}

///|
fn r10_isnull_setup() -> (@sqlopt.Database, @sqlopt.Database) raise {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script =
    #|CREATE TABLE adv_dept (d_id INT NOT NULL, d_name TEXT NOT NULL, budget FLOAT);
    #|INSERT INTO adv_dept VALUES
    #|  (1, 'ENG', 500.5), (2, 'SALES', 0.0), (3, 'GHOST', NULL), (4, 'INACTIVE_ONLY', -25.0);
    #|CREATE TABLE adv_emp (e_id INT NOT NULL, d_id INT, name TEXT NOT NULL, salary INT, bonus FLOAT, active BOOL, tier TEXT);
    #|INSERT INTO adv_emp VALUES
    #|  (101, 1, 'Alice', 120, 15.5, TRUE, 'SR'),
    #|  (102, 1, 'Bob', 80, NULL, TRUE, 'JR'),
    #|  (103, 1, 'Cara', NULL, -5.25, FALSE, NULL),
    #|  (104, 2, 'Dan', 200, 0.0, TRUE, 'SR'),
    #|  (105, 4, 'Eve', 90, 10.0, FALSE, 'MID'),
    #|  (106, NULL, 'Orphan', 150, NULL, NULL, NULL);
    #|CREATE TABLE adv_strings (s_id INT NOT NULL, grp INT NOT NULL, code TEXT, pat_target TEXT);
    #|INSERT INTO adv_strings VALUES
    #|  (1, 1, '', 'foo_bar'), (2, 1, 'A', 'fooXbar'), (3, 1, 'AA', 'fooXXbar'),
    #|  (4, 1, 'B', 'FOO_bar'), (5, 2, 'a', 'A123Z'), (6, 2, '10', 'AZ'),
    #|  (7, 2, '2', NULL), (8, 2, NULL, 'plain'), (9, 99, NULL, NULL),
    #|  (10, 99, NULL, 'only_pat');
    #|CREATE TABLE adv_nums (n_id INT NOT NULL, grp INT, a INT, b INT, f FLOAT);
    #|INSERT INTO adv_nums VALUES
    #|  (1, -10, -7, 2, -3.5), (2, -10, -7, 2, -1.5), (3, -10, 15, -4, 4.0),
    #|  (4, -1, 0, 3, 0.0), (5, -1, NULL, 5, 12.5), (6, 3, NULL, 1, NULL),
    #|  (7, 3, NULL, 2, NULL), (8, NULL, -1, 2, 10.0), (9, NULL, -1, 2, 20.0),
    #|  (10, NULL, 5, NULL, NULL);
    #|CREATE TABLE adv_empty (id INT NOT NULL, v INT, label TEXT);
    #|CREATE TABLE isn_basic (id INT NOT NULL, v INT, s TEXT, f FLOAT, b BOOL);
    #|INSERT INTO isn_basic VALUES
    #|  (1, 10, 'a', 1.5, TRUE), (2, NULL, NULL, NULL, NULL),
    #|  (3, 20, '', 2.5, FALSE), (4, NULL, 'x', 3.5, TRUE),
    #|  (5, 30, 'y', NULL, NULL);
    #|CREATE TABLE isn_nonnull (id INT NOT NULL, v INT NOT NULL, s TEXT NOT NULL, f FLOAT NOT NULL, b BOOL NOT NULL);
    #|INSERT INTO isn_nonnull VALUES
    #|  (1, 10, 'a', 1.5, TRUE), (2, 20, 'b', 2.5, FALSE),
    #|  (3, 30, 'c', 3.5, TRUE), (4, 40, 'd', 4.5, FALSE),
    #|  (5, 50, 'e', 5.5, TRUE);
    #|CREATE TABLE isn_allnull (id INT NOT NULL, v INT, s TEXT, f FLOAT, b BOOL);
    #|INSERT INTO isn_allnull VALUES
    #|  (1, NULL, NULL, NULL, NULL), (2, NULL, NULL, NULL, NULL),
    #|  (3, NULL, NULL, NULL, NULL), (4, NULL, NULL, NULL, NULL),
    #|  (5, NULL, NULL, NULL, NULL);
    #|CREATE TABLE isn_multi (id INT NOT NULL, col INT, other INT);
    #|INSERT INTO isn_multi VALUES
    #|  (1, NULL, 10), (2, NULL, 3), (3, 1, 10), (4, 2, 3), (5, NULL, 7);
    #|CREATE TABLE isn_expr (id INT NOT NULL, a INT, b INT);
    #|INSERT INTO isn_expr VALUES
    #|  (1, 1, 2), (2, NULL, 3), (3, 4, NULL), (4, NULL, NULL), (5, 5, 5);
    #|CREATE TABLE isn_agg (grp INT, x INT);
    #|INSERT INTO isn_agg VALUES
    #|  (1, NULL), (1, NULL), (2, 10), (2, NULL), (3, 5), (3, 6);
    #|CREATE TABLE isn_join_l (id INT NOT NULL, k INT);
    #|INSERT INTO isn_join_l VALUES (1, 1), (2, 2), (3, NULL);
    #|CREATE TABLE isn_join_r (id INT NOT NULL, k INT, rv TEXT);
    #|INSERT INTO isn_join_r VALUES (10, 1, 'r1'), (11, 3, 'r3'), (12, NULL, 'rn');
    #|ANALYZE;
  let full = script + r10_isnull_big_script() + "\nANALYZE;\n"
  let _ = db0.exec_script(full)
  let _ = db7.exec_script(full)
  r10_isnull_add_nan(db0)
  r10_isnull_add_nan(db7)
  (db0, db7)
}

///|
test "Round 10: IS NULL / IS NOT NULL basic nullable columns across O0..O8" {
  let (db0, db7) = r10_isnull_setup()
  let q_v_null = "SELECT id FROM isn_basic WHERE v IS NULL ORDER BY id ASC"
  let q_v_notnull = "SELECT id FROM isn_basic WHERE v IS NOT NULL ORDER BY id ASC"
  let r_v_null = r10_isnull_assert_equiv_all(db0, db7, q_v_null, ordered=true)
  r10_isnull_assert_row_ids(r_v_null, [2, 4])
  let r_v_notnull = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_v_notnull,
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_v_notnull, [1, 3, 5])

  let r_v_rows = r10_isnull_assert_equiv_all(
    db0,
    db7,
    "SELECT id, v FROM isn_basic WHERE v IS NULL ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_v_rows.rows.length(), 2)
  assert_true(@types.row_equiv(r_v_rows.rows[0], [Int(2), Null]))
  assert_true(@types.row_equiv(r_v_rows.rows[1], [Int(4), Null]))

  let r_f_null = r10_isnull_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM isn_basic WHERE f IS NULL ORDER BY id ASC",
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_f_null, [2, 5])
  let r_f_notnull = r10_isnull_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM isn_basic WHERE f IS NOT NULL ORDER BY id ASC",
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_f_notnull, [1, 3, 4])

  let r_b_null = r10_isnull_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM isn_basic WHERE b IS NULL ORDER BY id ASC",
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_b_null, [2, 5])
  let r_b_notnull = r10_isnull_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM isn_basic WHERE b IS NOT NULL ORDER BY id ASC",
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_b_notnull, [1, 3, 4])

  for
    lv in [
      @plan.OptLevel::O6_LateMat,
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    r10_isnull_assert_scan_stats(db7, q_v_null, lv, 1, 2)
    r10_isnull_assert_scan_stats(db7, q_v_notnull, lv, 1, 3)
  }

  let _ = db0.exec_script(
    "INSERT INTO isn_basic VALUES (6, NULL, 'z', 4.5, TRUE);",
  )
  let _ = db7.exec_script(
    "INSERT INTO isn_basic VALUES (6, NULL, 'z', 4.5, TRUE);",
  )
  let q_stale = "SELECT id FROM isn_basic WHERE v IS NULL ORDER BY id ASC"
  let r_stale = r10_isnull_assert_equiv_all(db0, db7, q_stale, ordered=true)
  r10_isnull_assert_row_ids(r_stale, [2, 4, 6])
  let q_stale_nn = "SELECT id FROM isn_basic WHERE v IS NOT NULL ORDER BY id ASC"
  let r_stale_nn = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_stale_nn,
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_stale_nn, [1, 3, 5])
}

///|
test "Round 10: IS NULL on NOT NULL column returns empty with zero probe work" {
  let (db0, db7) = r10_isnull_setup()
  let q_null = "SELECT id FROM isn_nonnull WHERE v IS NULL ORDER BY id ASC"
  let q_notnull = "SELECT id FROM isn_nonnull WHERE v IS NOT NULL ORDER BY id ASC"
  let r_null = r10_isnull_assert_equiv_all(db0, db7, q_null, ordered=true)
  assert_eq(r_null.rows.length(), 0)
  let r_notnull = r10_isnull_assert_equiv_all(db0, db7, q_notnull, ordered=true)
  r10_isnull_assert_row_ids(r_notnull, [1, 2, 3, 4, 5])

  for
    lv in [
      @plan.OptLevel::O6_LateMat,
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    r10_isnull_assert_scan_stats(db7, q_null, lv, 0, 0)
    r10_isnull_assert_scan_stats(db7, q_notnull, lv, 1, 5)
  }

  for
    q in [
      "SELECT id FROM isn_nonnull WHERE s IS NULL ORDER BY id ASC", "SELECT id FROM isn_nonnull WHERE f IS NULL ORDER BY id ASC",
      "SELECT id FROM isn_nonnull WHERE b IS NULL ORDER BY id ASC",
    ] {
    let r = r10_isnull_assert_equiv_all(db0, db7, q, ordered=true)
    assert_eq(r.rows.length(), 0)
    for
      lv in [
        @plan.OptLevel::O6_LateMat,
        @plan.OptLevel::O7_HolisticFusion,
        @plan.OptLevel::O8_CompiledPipeline,
      ] {
      r10_isnull_assert_scan_stats(db7, q, lv, 0, 0)
    }
  }

  for col in ["v", "s", "f", "b"] {
    r10_isnull_assert_null_count(db7, "isn_nonnull", col, 0)
  }
}

///|
test "Round 10: IS NULL on all-NULL column returns all rows; IS NOT NULL returns empty" {
  let (db0, db7) = r10_isnull_setup()
  let q_null = "SELECT id FROM isn_allnull WHERE v IS NULL ORDER BY id ASC"
  let q_notnull = "SELECT id FROM isn_allnull WHERE v IS NOT NULL ORDER BY id ASC"
  let r_null = r10_isnull_assert_equiv_all(db0, db7, q_null, ordered=true)
  r10_isnull_assert_row_ids(r_null, [1, 2, 3, 4, 5])
  let r_notnull = r10_isnull_assert_equiv_all(db0, db7, q_notnull, ordered=true)
  assert_eq(r_notnull.rows.length(), 0)

  for
    lv in [
      @plan.OptLevel::O6_LateMat,
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    r10_isnull_assert_scan_stats(db7, q_null, lv, 1, 5)
  }
  for
    lv in [
      @plan.OptLevel::O6_LateMat,
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    r10_isnull_assert_scan_stats(db7, q_notnull, lv, 1, 0)
  }
  let q_agg_null = "SELECT COUNT(*) AS c FROM isn_allnull WHERE v IS NULL"
  let q_agg_nn = "SELECT COUNT(*) AS c FROM isn_allnull WHERE v IS NOT NULL"
  let r_agg_null = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_agg_null,
    ordered=true,
  )
  assert_true(@types.value_equiv(r_agg_null.rows[0][0], Int(5)))
  let r_agg_nn = r10_isnull_assert_equiv_all(db0, db7, q_agg_nn, ordered=true)
  assert_true(@types.value_equiv(r_agg_nn.rows[0][0], Int(0)))
  for
    lv in [
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    r10_isnull_assert_scan_stats(db7, q_agg_null, lv, 1, 5)
    r10_isnull_assert_scan_stats(db7, q_agg_nn, lv, 0, 0)
  }

  for col in ["s", "f", "b"] {
    let qn = "SELECT id FROM isn_allnull WHERE " +
      col +
      " IS NULL ORDER BY id ASC"
    let rn = r10_isnull_assert_equiv_all(db0, db7, qn, ordered=true)
    r10_isnull_assert_row_ids(rn, [1, 2, 3, 4, 5])
    let qnn = "SELECT id FROM isn_allnull WHERE " +
      col +
      " IS NOT NULL ORDER BY id ASC"
    let rnn = r10_isnull_assert_equiv_all(db0, db7, qnn, ordered=true)
    assert_eq(rnn.rows.length(), 0)
  }
  for col in ["v", "s", "f", "b"] {
    r10_isnull_assert_null_count(db7, "isn_allnull", col, 5)
  }
}

///|
test "Round 10: IS NULL bitmap probe across 64-row word boundaries and padding" {
  let (db0, db7) = r10_isnull_setup()
  let q_null = "SELECT id FROM isn_130 WHERE v IS NULL ORDER BY id ASC"
  let q_notnull = "SELECT id FROM isn_130 WHERE v IS NOT NULL ORDER BY id ASC"
  let r_null = r10_isnull_assert_equiv_all(db0, db7, q_null, ordered=true)
  r10_isnull_assert_row_ids(r_null, [0, 63, 64, 65, 129])
  let r_notnull = r10_isnull_assert_equiv_all(db0, db7, q_notnull, ordered=true)
  assert_eq(r_notnull.rows.length(), 125)
  for row in r_notnull.rows {
    match row[0] {
      Int(id) => assert_true(id >= 0 && id < 130)
      _ => fail("Expected Int id")
    }
  }
  for
    lv in [
      @plan.OptLevel::O6_LateMat,
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    r10_isnull_assert_scan_stats(db7, q_null, lv, 3, 5)
    r10_isnull_assert_scan_stats(db7, q_notnull, lv, 3, 125)
  }

  let valid = FixedArray::make(3, 0UL)
  for r in 0..<130 {
    if r != 0 && r != 63 && r != 64 && r != 65 && r != 129 {
      valid[r >> 6] = valid[r >> 6] | (1UL << (r & 63))
    }
  }
  let (rows_null, words_null, matched_null) = @exec.collect_null_rows(
    valid, true, 130, 0, 130, true,
  )
  assert_eq(words_null, 3)
  assert_eq(matched_null, 5)
  assert_eq(rows_null.length(), 5)
  let expected_null = [0, 63, 64, 65, 129]
  for i in 0..<5 {
    assert_eq(rows_null[i], expected_null[i])
  }
  let (rows_nn, words_nn, matched_nn) = @exec.collect_null_rows(
    valid, true, 130, 0, 130, false,
  )
  assert_eq(words_nn, 3)
  assert_eq(matched_nn, 125)
  assert_eq(rows_nn.length(), 125)
  for i in 0..<125 {
    assert_true(rows_nn[i] >= 0 && rows_nn[i] < 130)
  }
  let (rows_part, words_part, matched_part) = @exec.collect_null_rows(
    valid, true, 130, 60, 70, true,
  )
  assert_eq(words_part, 2)
  assert_eq(matched_part, 3)
  assert_eq(rows_part.length(), 3)
  assert_eq(rows_part[0], 63)
  assert_eq(rows_part[1], 64)
  assert_eq(rows_part[2], 65)

  let (rows_empty_valid, words_ev, matched_ev) = @exec.collect_null_rows(
    [],
    true,
    130,
    0,
    130,
    true,
  )
  assert_eq(words_ev, 3)
  assert_eq(matched_ev, 130)
  assert_eq(rows_empty_valid.length(), 130)
  let (rows_empty_valid_nn, words_evn, matched_evn) = @exec.collect_null_rows(
    [],
    true,
    130,
    0,
    130,
    false,
  )
  assert_eq(words_evn, 3)
  assert_eq(matched_evn, 0)
  assert_eq(rows_empty_valid_nn.length(), 0)

  let (rows_nonnull_null, words_nn2, matched_nn2) = @exec.collect_null_rows(
    [],
    false,
    130,
    0,
    130,
    true,
  )
  assert_eq(words_nn2, 0)
  assert_eq(matched_nn2, 0)
  assert_eq(rows_nonnull_null.length(), 0)
  let (rows_nonnull_nn, words_nn3, matched_nn3) = @exec.collect_null_rows(
    [],
    false,
    130,
    0,
    130,
    false,
  )
  assert_eq(words_nn3, 3)
  assert_eq(matched_nn3, 130)
  assert_eq(rows_nonnull_nn.length(), 130)
}

///|
test "Round 10: IS NULL with multi-predicate, OR, projection and HAVING" {
  let (db0, db7) = r10_isnull_setup()
  let q_and = "SELECT id FROM isn_multi WHERE col IS NULL AND other > 5 ORDER BY id ASC"
  let r_and = r10_isnull_assert_equiv_all(db0, db7, q_and, ordered=true)
  r10_isnull_assert_row_ids(r_and, [1, 5])

  let q_or = "SELECT id FROM isn_multi WHERE col IS NULL OR col = 1 ORDER BY id ASC"
  let r_or = r10_isnull_assert_equiv_all(db0, db7, q_or, ordered=true)
  r10_isnull_assert_row_ids(r_or, [1, 2, 3, 5])

  let q_and_nn = "SELECT id FROM isn_multi WHERE col IS NOT NULL AND other > 5 ORDER BY id ASC"
  let r_and_nn = r10_isnull_assert_equiv_all(db0, db7, q_and_nn, ordered=true)
  r10_isnull_assert_row_ids(r_and_nn, [3])

  let q_proj = "SELECT id, col IS NULL AS isn FROM isn_multi ORDER BY id ASC"
  let r_proj = r10_isnull_assert_equiv_all(db0, db7, q_proj, ordered=true)
  assert_eq(r_proj.rows.length(), 5)
  let expected_isn = [true, true, false, false, true]
  for i in 0..<5 {
    assert_true(@types.value_equiv(r_proj.rows[i][1], Bool(expected_isn[i])))
  }
  let q_proj_nn = "SELECT id, col IS NOT NULL AS isnn FROM isn_multi ORDER BY id ASC"
  let r_proj_nn = r10_isnull_assert_equiv_all(db0, db7, q_proj_nn, ordered=true)
  for i in 0..<5 {
    assert_true(
      @types.value_equiv(r_proj_nn.rows[i][1], Bool(!expected_isn[i])),
    )
  }

  let q_hav_null = "SELECT grp, SUM(x) AS sx FROM isn_agg GROUP BY grp HAVING SUM(x) IS NULL ORDER BY grp ASC"
  let r_hav_null = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_hav_null,
    ordered=true,
  )
  assert_eq(r_hav_null.rows.length(), 1)
  assert_true(@types.row_equiv(r_hav_null.rows[0], [Int(1), Null]))

  let q_hav_nn = "SELECT grp, SUM(x) AS sx FROM isn_agg GROUP BY grp HAVING SUM(x) IS NOT NULL ORDER BY grp ASC"
  let r_hav_nn = r10_isnull_assert_equiv_all(db0, db7, q_hav_nn, ordered=true)
  assert_eq(r_hav_nn.rows.length(), 2)
  assert_true(@types.row_equiv(r_hav_nn.rows[0], [Int(2), Int(10)]))
  assert_true(@types.row_equiv(r_hav_nn.rows[1], [Int(3), Int(11)]))

  let q_hav_or = "SELECT grp FROM isn_agg GROUP BY grp HAVING SUM(x) IS NULL OR SUM(x) > 10 ORDER BY grp ASC"
  let r_hav_or = r10_isnull_assert_equiv_all(db0, db7, q_hav_or, ordered=true)
  r10_isnull_assert_row_ids(r_hav_or, [1, 3])
}

///|
test "Round 10: IS NULL vs = NULL, NOT (IS NULL), and expression IS NULL" {
  let (db0, db7) = r10_isnull_setup()
  let q_eq_null = "SELECT id FROM isn_expr WHERE a = NULL ORDER BY id ASC"
  let r_eq_null = r10_isnull_assert_equiv_all(db0, db7, q_eq_null, ordered=true)
  assert_eq(r_eq_null.rows.length(), 0)

  let q_is_null = "SELECT id FROM isn_expr WHERE a IS NULL ORDER BY id ASC"
  let r_is_null = r10_isnull_assert_equiv_all(db0, db7, q_is_null, ordered=true)
  r10_isnull_assert_row_ids(r_is_null, [2, 4])

  let q_not_is_null = "SELECT id FROM isn_expr WHERE NOT (a IS NULL) ORDER BY id ASC"
  let r_not_is_null = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_not_is_null,
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_not_is_null, [1, 3, 5])

  let q_is_not_null = "SELECT id FROM isn_expr WHERE a IS NOT NULL ORDER BY id ASC"
  let r_is_not_null = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_is_not_null,
    ordered=true,
  )
  assert_true(@types.results_equiv(r_not_is_null, r_is_not_null, ordered=true))

  let q_expr_null = "SELECT id FROM isn_expr WHERE (a + b) IS NULL ORDER BY id ASC"
  let r_expr_null = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_expr_null,
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_expr_null, [2, 3, 4])

  let q_expr_nn = "SELECT id FROM isn_expr WHERE (a + b) IS NOT NULL ORDER BY id ASC"
  let r_expr_nn = r10_isnull_assert_equiv_all(db0, db7, q_expr_nn, ordered=true)
  r10_isnull_assert_row_ids(r_expr_nn, [1, 5])

  let q_expr_proj = "SELECT id, (a + b) IS NULL AS isn FROM isn_expr ORDER BY id ASC"
  let r_expr_proj = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_expr_proj,
    ordered=true,
  )
  let expected_expr = [false, true, true, true, false]
  for i in 0..<5 {
    assert_true(
      @types.value_equiv(r_expr_proj.rows[i][1], Bool(expected_expr[i])),
    )
  }

  let q_expr_and = "SELECT id FROM isn_expr WHERE (a + b) IS NULL AND id > 2 ORDER BY id ASC"
  let r_expr_and = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_expr_and,
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_expr_and, [3, 4])

  let q_not_and = "SELECT id FROM isn_expr WHERE NOT (a IS NULL) AND b IS NOT NULL ORDER BY id ASC"
  let r_not_and = r10_isnull_assert_equiv_all(db0, db7, q_not_and, ordered=true)
  r10_isnull_assert_row_ids(r_not_and, [1, 5])
}

///|
test "Round 10: Float NaN is not NULL" {
  let (db0, db7) = r10_isnull_setup()
  let q_null = "SELECT id FROM isn_nan WHERE f IS NULL ORDER BY id ASC"
  let q_notnull = "SELECT id FROM isn_nan WHERE f IS NOT NULL ORDER BY id ASC"
  let r_null = r10_isnull_assert_equiv_all(db0, db7, q_null, ordered=true)
  r10_isnull_assert_row_ids(r_null, [2, 5])
  let r_notnull = r10_isnull_assert_equiv_all(db0, db7, q_notnull, ordered=true)
  r10_isnull_assert_row_ids(r_notnull, [1, 3, 4])

  let r_nan_and = r10_isnull_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM isn_nan WHERE f IS NULL AND id = 3 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_nan_and.rows.length(), 0)
  let r_nan_nn = r10_isnull_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM isn_nan WHERE f IS NOT NULL AND id = 3 ORDER BY id ASC",
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_nan_nn, [3])

  for
    lv in [
      @plan.OptLevel::O6_LateMat,
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    r10_isnull_assert_scan_stats(db7, q_null, lv, 1, 2)
    r10_isnull_assert_scan_stats(db7, q_notnull, lv, 1, 3)
  }
  r10_isnull_assert_null_count(db7, "isn_nan", "f", 2)
  match db7.catalog.get_table("isn_nan") {
    Some(t) => {
      let ct = t.ensure_col_store()
      assert_eq(@exec.col_null_count(ct, 1), 2)
    }
    None => fail("Missing isn_nan table")
  }
}

///|
test "Round 10: String and boolean columns, empty string, dictionary NULL" {
  let (db0, db7) = r10_isnull_setup()
  let q_s_null = "SELECT id FROM isn_basic WHERE s IS NULL ORDER BY id ASC"
  let q_s_nn = "SELECT id FROM isn_basic WHERE s IS NOT NULL ORDER BY id ASC"
  let r_s_null = r10_isnull_assert_equiv_all(db0, db7, q_s_null, ordered=true)
  r10_isnull_assert_row_ids(r_s_null, [2])
  let r_s_nn = r10_isnull_assert_equiv_all(db0, db7, q_s_nn, ordered=true)
  r10_isnull_assert_row_ids(r_s_nn, [1, 3, 4, 5])

  let r_empty = r10_isnull_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM isn_basic WHERE s = '' ORDER BY id ASC",
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_empty, [3])
  let r_empty_null = r10_isnull_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM isn_basic WHERE s IS NULL AND s = '' ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_empty_null.rows.length(), 0)

  let q_b_null = "SELECT id FROM isn_basic WHERE b IS NULL ORDER BY id ASC"
  let q_b_nn = "SELECT id FROM isn_basic WHERE b IS NOT NULL ORDER BY id ASC"
  let r_b_null = r10_isnull_assert_equiv_all(db0, db7, q_b_null, ordered=true)
  r10_isnull_assert_row_ids(r_b_null, [2, 5])
  let r_b_nn = r10_isnull_assert_equiv_all(db0, db7, q_b_nn, ordered=true)
  r10_isnull_assert_row_ids(r_b_nn, [1, 3, 4])
  let r_b_true = r10_isnull_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM isn_basic WHERE b = TRUE ORDER BY id ASC",
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_b_true, [1, 4])

  for
    lv in [
      @plan.OptLevel::O6_LateMat,
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    r10_isnull_assert_scan_stats(db7, q_s_null, lv, 1, 1)
    r10_isnull_assert_scan_stats(db7, q_s_nn, lv, 1, 4)
    r10_isnull_assert_scan_stats(db7, q_b_null, lv, 1, 2)
    r10_isnull_assert_scan_stats(db7, q_b_nn, lv, 1, 3)
  }

  r10_isnull_assert_null_count(db7, "isn_basic", "v", 2)
  r10_isnull_assert_null_count(db7, "isn_basic", "s", 1)
  r10_isnull_assert_null_count(db7, "isn_basic", "f", 2)
  r10_isnull_assert_null_count(db7, "isn_basic", "b", 2)

  match db7.catalog.get_table("isn_basic") {
    Some(t) => {
      let ct = t.ensure_col_store()
      assert_eq(@exec.col_null_count(ct, 1), 2)
      assert_eq(@exec.col_null_count(ct, 2), 1)
      assert_eq(@exec.col_null_count(ct, 3), 2)
      assert_eq(@exec.col_null_count(ct, 4), 2)
      match ct.cols[2] {
        StrCol(dict_ids~, valid~, has_nulls~, ..) => {
          assert_true(has_nulls)
          assert_eq(dict_ids[1], -1)
          assert_true(dict_ids[2] >= 0)
          assert_true(!@types.bitmap_is_valid(valid, 1))
          assert_true(@types.bitmap_is_valid(valid, 2))
        }
        _ => fail("Expected StrCol for isn_basic.s")
      }
    }
    None => fail("Missing isn_basic table")
  }
}

///|
test "Round 10: Clustered column with NULL keeps bitmap probe and no RangeScan absorption" {
  let (db0, db7) = r10_isnull_setup()
  match db7.stats.get_col_stats("isn_clustered", "k") {
    Some(cs) => {
      assert_true(!cs.is_sorted_asc)
      assert_eq(cs.null_count, 1)
    }
    None => fail("Missing stats for isn_clustered.k")
  }

  let q_null = "SELECT id FROM isn_clustered WHERE k IS NULL ORDER BY id ASC"
  let q_nn = "SELECT id FROM isn_clustered WHERE k IS NOT NULL ORDER BY id ASC"
  let r_null = r10_isnull_assert_equiv_all(db0, db7, q_null, ordered=true)
  r10_isnull_assert_row_ids(r_null, [50])
  let r_nn = r10_isnull_assert_equiv_all(db0, db7, q_nn, ordered=true)
  assert_eq(r_nn.rows.length(), 99)
  for row in r_nn.rows {
    match row[0] {
      Int(id) => assert_true(id != 50)
      _ => fail("Expected Int id")
    }
  }
  for
    lv in [
      @plan.OptLevel::O6_LateMat,
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    r10_isnull_assert_scan_stats(db7, q_null, lv, 2, 1)
    r10_isnull_assert_scan_stats(db7, q_nn, lv, 2, 99)
  }

  let q_range = "SELECT id FROM isn_clustered WHERE k > 10 AND k IS NOT NULL ORDER BY id ASC"
  let r_range = r10_isnull_assert_equiv_all(db0, db7, q_range, ordered=true)
  assert_eq(r_range.rows.length(), 88)

  for
    lv in [
      @plan.OptLevel::O6_LateMat,
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    let p_null = db7.explain(q_null, level=lv)
    let p_nn = db7.explain(q_nn, level=lv)
    let p_range = db7.explain(q_range, level=lv)
    assert_true(!p_null.contains("RangeScan"))
    assert_true(!p_nn.contains("RangeScan"))
    assert_true(!p_range.contains("RangeScan"))
  }
}

///|
test "Round 10: O7/O8 work equality and EXPLAIN labels for IS NULL probes" {
  let (db0, db7) = r10_isnull_setup()
  let queries = [
    "SELECT id FROM isn_basic WHERE v IS NULL ORDER BY id ASC", "SELECT id FROM isn_basic WHERE v IS NOT NULL ORDER BY id ASC",
    "SELECT id FROM isn_nonnull WHERE v IS NULL ORDER BY id ASC", "SELECT id FROM isn_nonnull WHERE v IS NOT NULL ORDER BY id ASC",
    "SELECT id FROM isn_allnull WHERE v IS NULL ORDER BY id ASC", "SELECT id FROM isn_allnull WHERE v IS NOT NULL ORDER BY id ASC",
    "SELECT id FROM isn_130 WHERE v IS NULL ORDER BY id ASC", "SELECT id FROM isn_130 WHERE v IS NOT NULL ORDER BY id ASC",
    "SELECT id FROM isn_nan WHERE f IS NULL ORDER BY id ASC", "SELECT id FROM isn_nan WHERE f IS NOT NULL ORDER BY id ASC",
    "SELECT id FROM isn_basic WHERE s IS NULL ORDER BY id ASC", "SELECT id FROM isn_basic WHERE b IS NOT NULL ORDER BY id ASC",
    "SELECT id FROM isn_multi WHERE col IS NULL AND other > 5 ORDER BY id ASC", "SELECT id FROM isn_expr WHERE (a + b) IS NULL ORDER BY id ASC",
    "SELECT l.id FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.k IS NULL ORDER BY l.id ASC",
    "SELECT l.id FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.k IS NOT NULL ORDER BY l.id ASC",
    "SELECT l.id FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.id IS NULL ORDER BY l.id ASC",
    "SELECT l.id FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.id IS NOT NULL ORDER BY l.id ASC",
    "SELECT COUNT(*) AS c FROM isn_basic WHERE v IS NULL", "SELECT COUNT(*) AS c FROM isn_basic WHERE v IS NOT NULL",
    "SELECT COUNT(*) AS c FROM isn_nonnull WHERE v IS NULL", "SELECT COUNT(*) AS c FROM isn_nonnull WHERE v IS NOT NULL",
    "SELECT COUNT(*) AS c FROM isn_allnull WHERE v IS NULL", "SELECT COUNT(*) AS c FROM isn_allnull WHERE v IS NOT NULL",
    "SELECT COUNT(*) AS c FROM isn_130 WHERE v IS NULL", "SELECT COUNT(*) AS c FROM isn_130 WHERE v IS NOT NULL",
    "SELECT COUNT(*) AS c FROM isn_nan WHERE f IS NULL", "SELECT COUNT(*) AS c FROM isn_nan WHERE f IS NOT NULL",
    "SELECT COUNT(*) AS c FROM isn_basic WHERE s IS NULL", "SELECT COUNT(*) AS c FROM isn_basic WHERE b IS NOT NULL",
    "SELECT COUNT(*) AS c FROM isn_multi WHERE col IS NULL AND other > 5", "SELECT COUNT(*) AS c FROM isn_expr WHERE (a + b) IS NULL",
    "SELECT COUNT(*) AS c FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.k IS NULL",
    "SELECT COUNT(*) AS c FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.k IS NOT NULL",
  ]
  for q in queries {
    let _ = r10_isnull_assert_equiv_all(db0, db7, q, ordered=true)
    r10_isnull_assert_o7_o8_work(db7, q, ordered=true)
  }
  let agg_stats = [
    ("SELECT COUNT(*) AS c FROM isn_basic WHERE v IS NULL", 1, 2),
    ("SELECT COUNT(*) AS c FROM isn_basic WHERE v IS NOT NULL", 1, 3),
    ("SELECT COUNT(*) AS c FROM isn_nonnull WHERE v IS NULL", 0, 0),
    ("SELECT COUNT(*) AS c FROM isn_nonnull WHERE v IS NOT NULL", 1, 5),
    ("SELECT COUNT(*) AS c FROM isn_allnull WHERE v IS NULL", 1, 5),
    ("SELECT COUNT(*) AS c FROM isn_allnull WHERE v IS NOT NULL", 0, 0),
    ("SELECT COUNT(*) AS c FROM isn_130 WHERE v IS NULL", 3, 5),
    ("SELECT COUNT(*) AS c FROM isn_130 WHERE v IS NOT NULL", 3, 125),
    ("SELECT COUNT(*) AS c FROM isn_nan WHERE f IS NULL", 1, 2),
    ("SELECT COUNT(*) AS c FROM isn_nan WHERE f IS NOT NULL", 1, 3),
    ("SELECT COUNT(*) AS c FROM isn_basic WHERE s IS NULL", 1, 1),
    ("SELECT COUNT(*) AS c FROM isn_basic WHERE b IS NOT NULL", 1, 3),
  ]
  for item in agg_stats {
    let (q, rs, lrs) = item
    for
      lv in [
        @plan.OptLevel::O7_HolisticFusion,
        @plan.OptLevel::O8_CompiledPipeline,
      ] {
      r10_isnull_assert_scan_stats(db7, q, lv, rs, lrs)
    }
  }
  for
    lv in [
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    let p = db7.explain(
      "SELECT id FROM isn_basic WHERE v IS NULL ORDER BY id ASC",
      level=lv,
      analyze=true,
    )
    assert_true(p.contains("Execution Stats"))
    assert_true(!p.contains("IsNullProbe"))
    assert_true(!p.contains("NullProbe"))
    assert_true(!p.contains("BitmapProbe"))
  }
}

///|
test "Round 10: A144-A147 IS NULL conformance queries" {
  let (db0, db7) = r10_isnull_setup()

  let q_a144 = "SELECT e_id, d_id FROM adv_emp WHERE d_id IS NULL ORDER BY e_id ASC"
  let r_a144 = r10_isnull_assert_equiv_all(db0, db7, q_a144, ordered=true)
  assert_eq(r_a144.rows.length(), 1)
  assert_true(@types.row_equiv(r_a144.rows[0], [Int(106), Null]))
  assert_eq(r_a144.columns.length(), 2)
  assert_eq(r_a144.columns[0], "e_id")
  assert_eq(r_a144.columns[1], "d_id")

  let q_a145 = "SELECT n_id, grp, a FROM adv_nums WHERE grp IS NOT NULL AND a IS NULL ORDER BY n_id ASC"
  let r_a145 = r10_isnull_assert_equiv_all(db0, db7, q_a145, ordered=true)
  assert_eq(r_a145.rows.length(), 3)
  assert_true(@types.row_equiv(r_a145.rows[0], [Int(5), Int(-1), Null]))
  assert_true(@types.row_equiv(r_a145.rows[1], [Int(6), Int(3), Null]))
  assert_true(@types.row_equiv(r_a145.rows[2], [Int(7), Int(3), Null]))

  let q_a146 = "SELECT s_id, code FROM adv_strings WHERE code IS NULL ORDER BY s_id ASC"
  let r_a146 = r10_isnull_assert_equiv_all(db0, db7, q_a146, ordered=true)
  assert_eq(r_a146.rows.length(), 3)
  assert_true(@types.row_equiv(r_a146.rows[0], [Int(8), Null]))
  assert_true(@types.row_equiv(r_a146.rows[1], [Int(9), Null]))
  assert_true(@types.row_equiv(r_a146.rows[2], [Int(10), Null]))

  let q_a147 = "SELECT d_id, d_name FROM adv_dept WHERE d_id IS NULL ORDER BY d_id ASC"
  let r_a147 = r10_isnull_assert_equiv_all(db0, db7, q_a147, ordered=true)
  assert_eq(r_a147.rows.length(), 0)
  assert_eq(r_a147.columns.length(), 2)
  assert_eq(r_a147.columns[0], "d_id")
  assert_eq(r_a147.columns[1], "d_name")
  for
    lv in [
      @plan.OptLevel::O6_LateMat,
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    r10_isnull_assert_scan_stats(db7, q_a147, lv, 0, 0)
  }

  let q_a147_nn = "SELECT d_id, d_name FROM adv_dept WHERE d_id IS NOT NULL ORDER BY d_id ASC"
  let r_a147_nn = r10_isnull_assert_equiv_all(db0, db7, q_a147_nn, ordered=true)
  assert_eq(r_a147_nn.rows.length(), 4)
  for
    lv in [
      @plan.OptLevel::O6_LateMat,
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    r10_isnull_assert_scan_stats(db7, q_a147_nn, lv, 1, 4)
  }
}

///|
test "Round 10: LEFT JOIN anti-join semantics and NullAbs IS NOT NULL promotion" {
  let (db0, db7) = r10_isnull_setup()
  let q_anti = "SELECT l.id, r.rv FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.k IS NULL ORDER BY l.id ASC"
  let r_anti = r10_isnull_assert_equiv_all(db0, db7, q_anti, ordered=true)
  assert_eq(r_anti.rows.length(), 2)
  assert_true(@types.row_equiv(r_anti.rows[0], [Int(2), Null]))
  assert_true(@types.row_equiv(r_anti.rows[1], [Int(3), Null]))

  let q_anti_rv = "SELECT l.id, r.rv FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.rv IS NULL ORDER BY l.id ASC"
  let r_anti_rv = r10_isnull_assert_equiv_all(db0, db7, q_anti_rv, ordered=true)
  assert_eq(r_anti_rv.rows.length(), 2)
  assert_true(@types.row_equiv(r_anti_rv.rows[0], [Int(2), Null]))
  assert_true(@types.row_equiv(r_anti_rv.rows[1], [Int(3), Null]))

  let q_or = "SELECT l.id FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.k IS NULL OR r.k = 3 ORDER BY l.id ASC"
  let r_or = r10_isnull_assert_equiv_all(db0, db7, q_or, ordered=true)
  r10_isnull_assert_row_ids(r_or, [2, 3])

  let q_promote = "SELECT l.id, r.rv FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.k IS NOT NULL ORDER BY l.id ASC"
  let r_promote = r10_isnull_assert_equiv_all(db0, db7, q_promote, ordered=true)
  assert_eq(r_promote.rows.length(), 1)
  assert_true(@types.row_equiv(r_promote.rows[0], [Int(1), Str("r1")]))

  let q_promote_and = "SELECT l.id FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.k IS NOT NULL AND r.rv IS NOT NULL ORDER BY l.id ASC"
  let r_promote_and = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_promote_and,
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_promote_and, [1])

  let q_anti_pk = "SELECT l.id FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.id IS NULL ORDER BY l.id ASC"
  let r_anti_pk = r10_isnull_assert_equiv_all(db0, db7, q_anti_pk, ordered=true)
  r10_isnull_assert_row_ids(r_anti_pk, [2, 3])
  let p_anti_pk = db7.explain(q_anti_pk, level=@plan.OptLevel::O1_Rewrite)
  assert_true(p_anti_pk.contains("LEFT JOIN"))

  let q_promote_pk = "SELECT l.id FROM isn_join_l l LEFT JOIN isn_join_r r ON l.k = r.k WHERE r.id IS NOT NULL ORDER BY l.id ASC"
  let r_promote_pk = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_promote_pk,
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_promote_pk, [1])
  let p_promote_pk = db7.explain(q_promote_pk, level=@plan.OptLevel::O1_Rewrite)
  assert_true(p_promote_pk.contains("INNER JOIN"))

  let p_anti = db7.explain(q_anti, level=@plan.OptLevel::O1_Rewrite)
  assert_true(p_anti.contains("LEFT JOIN"))
  let p_promote = db7.explain(q_promote, level=@plan.OptLevel::O1_Rewrite)
  assert_true(p_promote.contains("INNER JOIN"))
  assert_true(!p_promote.contains("LEFT JOIN"))
  for
    lv in [
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    let p_anti_lv = db7.explain(q_anti, level=lv)
    assert_true(p_anti_lv.contains("LEFT JOIN"))
    let p_promote_lv = db7.explain(q_promote, level=lv)
    assert_true(p_promote_lv.contains("INNER JOIN"))
  }

  let cid : @plan.ColId = { id: 0, }
  let schema : Array[@plan.ColMeta] = [
    {
      col_id: cid,
      rel_id: 0,
      table_alias: "r",
      base_table: "r",
      base_col: "k",
      name: "k",
      col_type: TInt,
      nullable: true,
    },
  ]
  assert_true(
    @optimizer.is_null_rejecting(
      @plan.BExpr::Unary(op=@sql.IsNotNull, @plan.BExpr::Col(cid)),
      schema,
    ),
  )
  assert_true(
    !@optimizer.is_null_rejecting(
      @plan.BExpr::Unary(op=@sql.IsNull, @plan.BExpr::Col(cid)),
      schema,
    ),
  )
}

///|
test "Round 10: verified IS NULL probe theorems and direct bitmap helpers" {
  assert_eq(@verified.is_null_probe_complement(3, 10), 7)
  assert_eq(@verified.is_null_probe_complement(0, 0), 0)
  assert_eq(@verified.is_null_probe_complement(10, 10), 0)
  assert_eq(@verified.is_null_probe_3vl(true, false), 1)
  assert_eq(@verified.is_null_probe_3vl(true, true), 0)
  assert_eq(@verified.is_null_probe_3vl(false, true), 1)
  assert_eq(@verified.is_null_probe_3vl(false, false), 0)

  let (db0, db7) = r10_isnull_setup()
  for db in [db0, db7] {
    r10_isnull_add_tnull(db)
  }
  let q_tnull_null = "SELECT id FROM isn_tnull WHERE x IS NULL ORDER BY id ASC"
  let q_tnull_nn = "SELECT id FROM isn_tnull WHERE x IS NOT NULL ORDER BY id ASC"
  let r_tnull_null = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_tnull_null,
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_tnull_null, [2, 4])
  let r_tnull_nn = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_tnull_nn,
    ordered=true,
  )
  r10_isnull_assert_row_ids(r_tnull_nn, [1, 3])

  let q_empty_null = "SELECT id FROM adv_empty WHERE v IS NULL ORDER BY id ASC"
  let q_empty_nn = "SELECT id FROM adv_empty WHERE v IS NOT NULL ORDER BY id ASC"
  let r_empty_null = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_empty_null,
    ordered=true,
  )
  assert_eq(r_empty_null.rows.length(), 0)
  let r_empty_nn = r10_isnull_assert_equiv_all(
    db0,
    db7,
    q_empty_nn,
    ordered=true,
  )
  assert_eq(r_empty_nn.rows.length(), 0)
  for
    lv in [
      @plan.OptLevel::O6_LateMat,
      @plan.OptLevel::O7_HolisticFusion,
      @plan.OptLevel::O8_CompiledPipeline,
    ] {
    r10_isnull_assert_scan_stats(db7, q_empty_null, lv, 0, 0)
    r10_isnull_assert_scan_stats(db7, q_empty_nn, lv, 0, 0)
  }
  match db7.catalog.get_table("adv_empty") {
    Some(t) => {
      let ct = t.ensure_col_store()
      assert_eq(@exec.col_null_count(ct, 1), 0)
    }
    None => fail("Missing adv_empty table")
  }
}
