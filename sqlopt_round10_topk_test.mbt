///|
/// Round 10 (`R10-4` — Top-K heap for `ORDER BY ... LIMIT`):
/// 1. Bounded heap capacity `min(ng, offset + limit)` (overflow-safe via
///    `@verified.topk_heap_capacity`), arbitrary LIMIT/OFFSET, LIMIT 0, k > rows,
///    OFFSET > rows, `LIMIT INT32_MAX + OFFSET`.
/// 2. Multi-key ORDER BY, ASC/DESC, NULL ordering (`ASC NULLS LAST` / `DESC NULLS FIRST`),
///    NaN ordering, stable input-index tie-breakers, expression/string/float keys.
/// 3. `DISTINCT + ORDER BY + LIMIT`, projection above sort (all-slot pushdown vs
///    non-slot full evaluation), aggregate + Top-K (HashAggregate / StreamAggregate
///    `max_groups` early stop), set-op compound tail, empty/single-row inputs.
/// 4. A148–A151 conformance cases, EXPLAIN labels, telemetry work drop vs O0,
///    and bit-exact `O0 === O1 === ... === O8` equivalence with O7 === O8 work.

///|
fn r10_topk_assert_all(
  db : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db.query_with_level(sql_text, O0_Baseline)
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
    let r = db.query_with_level(sql_text, lv)
    assert_true(@types.results_equiv(r0, r, ordered~))
  }
  r0
}

///|
fn r10_topk_setup() -> @sqlopt.Database raise {
  let db = @sqlopt.Database::new(level=O0_Baseline)
  let base =
    #|CREATE TABLE adv_emp (
    #|  e_id INT NOT NULL,
    #|  d_id INT,
    #|  name TEXT NOT NULL,
    #|  salary INT,
    #|  bonus FLOAT,
    #|  active BOOL,
    #|  tier TEXT
    #|);
    #|INSERT INTO adv_emp VALUES
    #|  (101, 1, 'Alice', 120, 15.5, TRUE, 'SR'),
    #|  (102, 1, 'Bob', 80, NULL, TRUE, 'JR'),
    #|  (103, 1, 'Cara', NULL, -5.25, FALSE, NULL),
    #|  (104, 2, 'Dan', 200, 0.0, TRUE, 'SR'),
    #|  (105, 4, 'Eve', 90, 10.0, FALSE, 'MID'),
    #|  (106, NULL, 'Orphan', 150, NULL, NULL, NULL);
    #|CREATE TABLE adv_strings (
    #|  s_id INT NOT NULL,
    #|  grp INT NOT NULL,
    #|  code TEXT,
    #|  pat_target TEXT
    #|);
    #|INSERT INTO adv_strings VALUES
    #|  (1, 1, '', 'foo_bar'),
    #|  (2, 1, 'A', 'fooXbar'),
    #|  (3, 1, 'AA', 'fooXXbar'),
    #|  (4, 1, 'B', 'FOO_bar'),
    #|  (5, 2, 'a', 'A123Z'),
    #|  (6, 2, '10', 'AZ'),
    #|  (7, 2, '2', NULL),
    #|  (8, 2, NULL, 'plain'),
    #|  (9, 99, NULL, NULL),
    #|  (10, 99, NULL, 'only_pat');
    #|CREATE TABLE topk_basic (id INT NOT NULL, k INT, s TEXT);
    #|INSERT INTO topk_basic VALUES
    #|  (1, 30, 'c'), (2, 10, 'a'), (3, 20, 'b'), (4, 10, 'd'), (5, 40, 'e'),
    #|  (6, 20, 'f'), (7, 5, 'g'), (8, 50, 'h'), (9, 15, 'i'), (10, 25, 'j');
    #|CREATE TABLE topk_tie (id INT NOT NULL, k INT, g INT);
    #|INSERT INTO topk_tie VALUES
    #|  (1, 5, 1), (2, 5, 2), (3, 5, 0), (4, 5, 1), (5, 5, 2), (6, 5, 0),
    #|  (7, 5, 1), (8, 5, 2), (9, 5, 0), (10, 5, 1), (11, 5, 2), (12, 5, 0);
    #|CREATE TABLE topk_div (id INT NOT NULL, k INT);
    #|INSERT INTO topk_div VALUES (1, 10), (2, 5), (3, 3), (4, 8), (5, 1), (6, 7);
    #|CREATE TABLE topk_empty (id INT NOT NULL, k INT);
    #|CREATE TABLE topk_one (id INT NOT NULL, k INT);
    #|INSERT INTO topk_one VALUES (1, 7);
    #|CREATE TABLE topk_u1 (x INT, tag TEXT);
    #|CREATE TABLE topk_u2 (x INT, tag TEXT);
    #|INSERT INTO topk_u1 VALUES (1, 'a'), (2, 'b'), (2, 'c'), (NULL, 'n1'), (3, 'd');
    #|INSERT INTO topk_u2 VALUES (2, 'e'), (NULL, 'n2'), (4, 'f'), (1, 'g');
  let _ = db.exec_script(base)

  let stream = StringBuilder()
  stream.write_string(
    "CREATE TABLE topk_stream (g INT NOT NULL, v INT);\nINSERT INTO topk_stream VALUES ",
  )
  let mut first = true
  for g in 1..<=80 {
    for v in [g % 5, g * 2 % 5] {
      if !first {
        stream.write_string(", ")
      }
      first = false
      stream.write_string("(" + g.to_string() + ", " + v.to_string() + ")")
    }
  }
  stream.write_string(";\n")
  let _ = db.exec_script(stream.to_string())

  let big = StringBuilder()
  big.write_string(
    "CREATE TABLE topk_big (id INT NOT NULL, k INT, g INT, v INT, f FLOAT);\nINSERT INTO topk_big VALUES ",
  )
  for i in 1..<=200 {
    if i > 1 {
      big.write_string(", ")
    }
    let k = i * 37 % 101
    let g = i % 80
    let v_s = if i % 17 == 0 { "NULL" } else { (i * 13 % 50).to_string() }
    let f = (i % 23).to_double() / 2.0
    big.write_string(
      "(" +
      i.to_string() +
      ", " +
      k.to_string() +
      ", " +
      g.to_string() +
      ", " +
      v_s +
      ", " +
      f.to_string() +
      ")",
    )
  }
  big.write_string(";\n")
  let _ = db.exec_script(big.to_string())

  let nan = 0.0 / 0.0
  let nan_tbl = db.catalog.create_table("topk_nan", [
    { name: "id", col_type: @types.TInt, nullable: false, },
    { name: "f", col_type: @types.TFloat, nullable: true, },
  ])
  nan_tbl.insert_row([Int(1), Float(2.0)])
  nan_tbl.insert_row([Int(2), Float(nan)])
  nan_tbl.insert_row([Int(3), Null])
  nan_tbl.insert_row([Int(4), Float(-1.0)])
  nan_tbl.insert_row([Int(5), Float(nan)])
  nan_tbl.insert_row([Int(6), Float(0.0)])
  db.analyze_all()
  db
}

///|
fn r10_topk_expect_ints(
  res : @types.QueryResult,
  expected : Array[Int32],
) -> Unit raise {
  assert_eq(res.rows.length(), expected.length())
  for i in 0..<expected.length() {
    assert_true(@types.value_equiv(res.rows[i][0], Int(expected[i])))
  }
}

///|
test "Round 10: Top-K heap primitive and capacity overflow safety" {
  assert_eq(@verified.topk_heap_capacity(10, 2, 3), 5)
  assert_eq(@verified.topk_heap_capacity(10, 8, 5), 10)
  assert_eq(@verified.topk_heap_capacity(10, 0, 2147483647), 10)
  assert_eq(@exec.topk_capacity_safe(10, -1, 5), 5)
  assert_eq(@exec.topk_capacity_safe(10, 8, 5), 10)
  assert_eq(@exec.topk_capacity_safe(10, 0, 2147483647), 10)
  let vals : Array[Int32] = [5, 1, 4, 2, 3]
  let top3 = @exec.topk_heap_select(5, 3, (i, j) => {
    if vals[i] != vals[j] {
      vals[i] < vals[j]
    } else {
      i < j
    }
  })
  assert_eq(top3.length(), 3)
  assert_eq(top3[0], 1)
  assert_eq(top3[1], 3)
  assert_eq(top3[2], 4)
  let all = @exec.topk_heap_select(5, 10, (i, j) => {
    if vals[i] != vals[j] {
      vals[i] < vals[j]
    } else {
      i < j
    }
  })
  assert_eq(all.length(), 5)
  assert_eq(all[0], 1)
  assert_eq(all[4], 0)
  let none = @exec.topk_heap_select(5, 0, (i, j) => i < j)
  assert_eq(none.length(), 0)
  let tied : Array[Int32] = [2, 1, 2, 1, 2]
  let top_tied = @exec.topk_heap_select(5, 3, (i, j) => {
    if tied[i] != tied[j] {
      tied[i] < tied[j]
    } else {
      i < j
    }
  })
  assert_eq(top_tied.length(), 3)
  assert_eq(top_tied[0], 1)
  assert_eq(top_tied[1], 3)
  assert_eq(top_tied[2], 0)
  let mut seed = 12345
  for trial in 0..<50 {
    let n = 1 + trial * 7 % 40
    let k = trial * 13 % (n + 3)
    let arr : Array[Int32] = Array::make(n, 0)
    for i in 0..<n {
      seed = (seed * 37 + 11) % 1000003
      arr[i] = seed % 17
    }
    let got = @exec.topk_heap_select(n, k, (i, j) => {
      if arr[i] != arr[j] {
        arr[i] < arr[j]
      } else {
        i < j
      }
    })
    let ord : Array[Int32] = Array::make(n, 0)
    for i in 0..<n {
      ord[i] = i
    }
    ord.sort_by((i, j) => {
      if arr[i] != arr[j] {
        if arr[i] < arr[j] {
          -1
        } else {
          1
        }
      } else if i < j {
        -1
      } else if i > j {
        1
      } else {
        0
      }
    })
    let expected_len = if k < n { k } else { n }
    assert_eq(got.length(), expected_len)
    for t in 0..<expected_len {
      assert_eq(got[t], ord[t])
    }
  }
}

///|
test "Round 10: Top-K A148-A151 conformance (DESC NULLS FIRST + OFFSET, ASC NULLS LAST + ties, capacity > rows, string keys)" {
  let db = r10_topk_setup()
  let r148 = r10_topk_assert_all(
    db,
    "SELECT e_id, salary FROM adv_emp ORDER BY salary DESC, e_id ASC LIMIT 3 OFFSET 1",
    ordered=true,
  )
  assert_eq(r148.rows.length(), 3)
  assert_true(@types.value_equiv(r148.rows[0][0], Int(104)))
  assert_true(@types.value_equiv(r148.rows[0][1], Int(200)))
  assert_true(@types.value_equiv(r148.rows[1][0], Int(106)))
  assert_true(@types.value_equiv(r148.rows[1][1], Int(150)))
  assert_true(@types.value_equiv(r148.rows[2][0], Int(101)))
  assert_true(@types.value_equiv(r148.rows[2][1], Int(120)))

  let r149 = r10_topk_assert_all(
    db,
    "SELECT e_id, bonus FROM adv_emp ORDER BY bonus ASC, e_id ASC LIMIT 4",
    ordered=true,
  )
  assert_eq(r149.rows.length(), 4)
  assert_true(@types.value_equiv(r149.rows[0][0], Int(103)))
  assert_true(@types.value_equiv(r149.rows[0][1], Float(-5.25)))
  assert_true(@types.value_equiv(r149.rows[1][0], Int(104)))
  assert_true(@types.value_equiv(r149.rows[1][1], Float(0.0)))
  assert_true(@types.value_equiv(r149.rows[2][0], Int(105)))
  assert_true(@types.value_equiv(r149.rows[2][1], Float(10.0)))
  assert_true(@types.value_equiv(r149.rows[3][0], Int(101)))
  assert_true(@types.value_equiv(r149.rows[3][1], Float(15.5)))

  let r150 = r10_topk_assert_all(
    db,
    "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT 100 OFFSET 2",
    ordered=true,
  )
  r10_topk_expect_ints(r150, [103, 104, 105, 106])

  let r151 = r10_topk_assert_all(
    db,
    "SELECT s_id, code FROM adv_strings ORDER BY code DESC, s_id ASC LIMIT 3",
    ordered=true,
  )
  assert_eq(r151.rows.length(), 3)
  assert_true(@types.value_equiv(r151.rows[0][0], Int(8)))
  assert_true(r151.rows[0][1] is Null)
  assert_true(@types.value_equiv(r151.rows[1][0], Int(9)))
  assert_true(r151.rows[1][1] is Null)
  assert_true(@types.value_equiv(r151.rows[2][0], Int(10)))
  assert_true(r151.rows[2][1] is Null)
}

///|
test "Round 10: Top-K basic LIMIT 0 / small / large (>64) / k > rows" {
  let db = r10_topk_setup()
  let r5 = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 5",
    ordered=true,
  )
  r10_topk_expect_ints(r5, [7, 2, 4, 9, 3])

  let r100 = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 100",
    ordered=true,
  )
  r10_topk_expect_ints(r100, [7, 2, 4, 9, 3, 6, 10, 1, 5, 8])

  let r0 = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 0",
    ordered=true,
  )
  assert_eq(r0.rows.length(), 0)

  let r0_off = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 0 OFFSET 3",
    ordered=true,
  )
  assert_eq(r0_off.rows.length(), 0)

  let r_desc = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k DESC LIMIT 5",
    ordered=true,
  )
  r10_topk_expect_ints(r_desc, [8, 5, 1, 10, 3])

  let r_big_lim = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 2147483647",
    ordered=true,
  )
  r10_topk_expect_ints(r_big_lim, [7, 2, 4, 9, 3, 6, 10, 1, 5, 8])
}

///|
test "Round 10: Top-K OFFSET combinations and INT32_MAX overflow boundaries" {
  let db = r10_topk_setup()
  let r_off0 = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 3 OFFSET 0",
    ordered=true,
  )
  r10_topk_expect_ints(r_off0, [7, 2, 4])

  let r_off5 = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 4 OFFSET 5",
    ordered=true,
  )
  r10_topk_expect_ints(r_off5, [6, 10, 1, 5])

  let r_off8 = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 5 OFFSET 8",
    ordered=true,
  )
  r10_topk_expect_ints(r_off8, [5, 8])

  let r_off_eq = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 5 OFFSET 10",
    ordered=true,
  )
  assert_eq(r_off_eq.rows.length(), 0)

  let r_off_over = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 5 OFFSET 100",
    ordered=true,
  )
  assert_eq(r_off_over.rows.length(), 0)

  let r_max_off = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 2147483647 OFFSET 2",
    ordered=true,
  )
  r10_topk_expect_ints(r_max_off, [4, 9, 3, 6, 10, 1, 5, 8])

  let r_max_both = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 2147483647 OFFSET 2147483647",
    ordered=true,
  )
  assert_eq(r_max_both.rows.length(), 0)

  let r_max_off_only = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k ASC LIMIT 5 OFFSET 2147483647",
    ordered=true,
  )
  assert_eq(r_max_off_only.rows.length(), 0)
}

///|
test "Round 10: Top-K ties tie-breaker (all-equal keys, multi-key, OFFSET slice)" {
  let db = r10_topk_setup()
  let r_tie = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_tie ORDER BY k ASC LIMIT 5",
    ordered=true,
  )
  r10_topk_expect_ints(r_tie, [1, 2, 3, 4, 5])

  let r_tie_off = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_tie ORDER BY k ASC LIMIT 5 OFFSET 2",
    ordered=true,
  )
  r10_topk_expect_ints(r_tie_off, [3, 4, 5, 6, 7])

  let r_tie_desc = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_tie ORDER BY k DESC, id ASC LIMIT 5",
    ordered=true,
  )
  r10_topk_expect_ints(r_tie_desc, [1, 2, 3, 4, 5])

  let r_tie_desc2 = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_tie ORDER BY k DESC, id DESC LIMIT 5",
    ordered=true,
  )
  r10_topk_expect_ints(r_tie_desc2, [12, 11, 10, 9, 8])

  let r_tie_multi = r10_topk_assert_all(
    db,
    "SELECT id, k, g FROM topk_tie ORDER BY k ASC, g DESC, id ASC LIMIT 5",
    ordered=true,
  )
  // g DESC: g=2 -> ids 2,5,8,11; g=1 -> ids 1,4,7,10; g=0 -> ids 3,6,9,12
  r10_topk_expect_ints(r_tie_multi, [2, 5, 8, 11, 1])

  let r_basic_tie = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k DESC, id ASC LIMIT 5",
    ordered=true,
  )
  r10_topk_expect_ints(r_basic_tie, [8, 5, 1, 10, 3])
}

///|
test "Round 10: Top-K NULL and NaN ordering (ASC NULLS LAST / DESC NULLS FIRST, stable NaN)" {
  let db = r10_topk_setup()
  let r_asc = r10_topk_assert_all(
    db,
    "SELECT id, f FROM topk_nan ORDER BY f ASC LIMIT 4",
    ordered=true,
  )
  r10_topk_expect_ints(r_asc, [4, 6, 1, 2])

  let r_desc = r10_topk_assert_all(
    db,
    "SELECT id, f FROM topk_nan ORDER BY f DESC LIMIT 4",
    ordered=true,
  )
  r10_topk_expect_ints(r_desc, [3, 2, 5, 1])

  let r_asc_all = r10_topk_assert_all(
    db,
    "SELECT id, f FROM topk_nan ORDER BY f ASC LIMIT 6",
    ordered=true,
  )
  r10_topk_expect_ints(r_asc_all, [4, 6, 1, 2, 5, 3])

  let r_desc_all = r10_topk_assert_all(
    db,
    "SELECT id, f FROM topk_nan ORDER BY f DESC LIMIT 6",
    ordered=true,
  )
  r10_topk_expect_ints(r_desc_all, [3, 2, 5, 1, 6, 4])

  let r_sal_asc = r10_topk_assert_all(
    db,
    "SELECT e_id, salary FROM adv_emp ORDER BY salary ASC LIMIT 3",
    ordered=true,
  )
  r10_topk_expect_ints(r_sal_asc, [102, 105, 101])

  let r_sal_desc = r10_topk_assert_all(
    db,
    "SELECT e_id, salary FROM adv_emp ORDER BY salary DESC LIMIT 3",
    ordered=true,
  )
  r10_topk_expect_ints(r_sal_desc, [103, 104, 106])
}

///|
test "Round 10: Top-K multi-key (2/3+ keys), expression keys, and DISTINCT + ORDER BY + LIMIT" {
  let db = r10_topk_setup()
  let r_2key = r10_topk_assert_all(
    db,
    "SELECT id, k, s FROM topk_basic ORDER BY k ASC, id DESC LIMIT 6",
    ordered=true,
  )
  r10_topk_expect_ints(r_2key, [7, 4, 2, 9, 6, 3])

  let r_3key = r10_topk_assert_all(
    db,
    "SELECT id, k, s FROM topk_basic ORDER BY k ASC, id DESC, s ASC LIMIT 6",
    ordered=true,
  )
  r10_topk_expect_ints(r_3key, [7, 4, 2, 9, 6, 3])

  let r_mixed = r10_topk_assert_all(
    db,
    "SELECT id, k, s FROM topk_basic ORDER BY k DESC, id ASC LIMIT 6",
    ordered=true,
  )
  r10_topk_expect_ints(r_mixed, [8, 5, 1, 10, 3, 6])

  let r_expr = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k * 2 + id DESC LIMIT 5",
    ordered=true,
  )
  r10_topk_expect_ints(r_expr, [8, 5, 1, 10, 6])

  let r_expr_asc = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k * 2 + id ASC LIMIT 3",
    ordered=true,
  )
  r10_topk_expect_ints(r_expr_asc, [7, 2, 4])

  let r_dist = r10_topk_assert_all(
    db,
    "SELECT DISTINCT k FROM topk_basic ORDER BY k DESC LIMIT 4",
    ordered=true,
  )
  r10_topk_expect_ints(r_dist, [50, 40, 30, 25])

  let r_dist2 = r10_topk_assert_all(
    db,
    "SELECT DISTINCT k, s FROM topk_basic ORDER BY k ASC, s ASC LIMIT 5",
    ordered=true,
  )
  assert_eq(r_dist2.rows.length(), 5)
  assert_true(@types.value_equiv(r_dist2.rows[0][0], Int(5)))
  assert_true(@types.value_equiv(r_dist2.rows[1][0], Int(10)))
  assert_true(@types.value_equiv(r_dist2.rows[2][0], Int(10)))
  assert_true(@types.value_equiv(r_dist2.rows[3][0], Int(15)))
  assert_true(@types.value_equiv(r_dist2.rows[4][0], Int(20)))
}

///|
test "Round 10: Top-K HashAggregate (>64 groups, HAVING, COUNT/AVG/MIN/MAX, 2/3-key ORDER BY)" {
  let db = r10_topk_setup()
  let q_mix = "SELECT g, SUM(v) AS sv, COUNT(*) AS c, AVG(v) AS av, MIN(v) AS mn, MAX(v) AS mx FROM topk_big GROUP BY g ORDER BY sv DESC, g ASC LIMIT 10 OFFSET 2"
  let r_mix = r10_topk_assert_all(db, q_mix, ordered=true)
  assert_eq(r_mix.rows.length(), 10)
  let exp_mix = db.explain(q_mix, level=O7_HolisticFusion)
  assert_true(exp_mix.contains("HashAggregate"))

  let q_hav = "SELECT g, SUM(v) AS sv FROM topk_big GROUP BY g HAVING SUM(v) IS NOT NULL AND SUM(v) >= 20 ORDER BY sv DESC, g ASC LIMIT 7 OFFSET 3"
  let r_hav = r10_topk_assert_all(db, q_hav, ordered=true)
  assert_eq(r_hav.rows.length(), 7)

  let q_cnt = "SELECT g, COUNT(*) AS c FROM topk_big GROUP BY g ORDER BY c DESC, g ASC LIMIT 5"
  let r_cnt = r10_topk_assert_all(db, q_cnt, ordered=true)
  assert_eq(r_cnt.rows.length(), 5)

  let q_3key = "SELECT g, SUM(v) AS sv, COUNT(*) AS c FROM topk_big GROUP BY g ORDER BY sv DESC, g ASC, c DESC LIMIT 8"
  let r_3key = r10_topk_assert_all(db, q_3key, ordered=true)
  assert_eq(r_3key.rows.length(), 8)

  let q_single = "SELECT g, SUM(v) AS sv FROM topk_big GROUP BY g ORDER BY sv DESC LIMIT 5"
  let r_single = r10_topk_assert_all(db, q_single, ordered=true)
  assert_eq(r_single.rows.length(), 5)

  let q_agg_expr = "SELECT g, SUM(v) AS sv FROM topk_big GROUP BY g ORDER BY SUM(v) + COUNT(*) DESC, g ASC LIMIT 5"
  let r_agg_expr = r10_topk_assert_all(db, q_agg_expr, ordered=true)
  assert_eq(r_agg_expr.rows.length(), 5)

  let q_off_over = "SELECT g, SUM(v) AS sv FROM topk_big GROUP BY g ORDER BY sv DESC, g ASC LIMIT 5 OFFSET 200"
  let r_off_over = r10_topk_assert_all(db, q_off_over, ordered=true)
  assert_eq(r_off_over.rows.length(), 0)
}

///|
test "Round 10: Top-K StreamAggregate (max_groups early stop, DESC, SUM DESC full agg + heap)" {
  let db = r10_topk_setup()
  let q_asc = "SELECT g, SUM(v) AS sv FROM topk_stream GROUP BY g ORDER BY g ASC LIMIT 10 OFFSET 2"
  let r_asc = r10_topk_assert_all(db, q_asc, ordered=true)
  assert_eq(r_asc.rows.length(), 10)
  assert_true(@types.value_equiv(r_asc.rows[0][0], Int(3)))
  assert_true(@types.value_equiv(r_asc.rows[9][0], Int(12)))

  let q_desc = "SELECT g, SUM(v) AS sv FROM topk_stream GROUP BY g ORDER BY g DESC LIMIT 10 OFFSET 2"
  let r_desc = r10_topk_assert_all(db, q_desc, ordered=true)
  assert_eq(r_desc.rows.length(), 10)
  assert_true(@types.value_equiv(r_desc.rows[0][0], Int(78)))
  assert_true(@types.value_equiv(r_desc.rows[9][0], Int(69)))

  let q_sum = "SELECT g, SUM(v) AS sv FROM topk_stream GROUP BY g ORDER BY sv DESC, g ASC LIMIT 10 OFFSET 2"
  let r_sum = r10_topk_assert_all(db, q_sum, ordered=true)
  assert_eq(r_sum.rows.length(), 10)

  let q_lim0 = "SELECT g, SUM(v) AS sv FROM topk_stream GROUP BY g ORDER BY g ASC LIMIT 0"
  let r_lim0 = r10_topk_assert_all(db, q_lim0, ordered=true)
  assert_eq(r_lim0.rows.length(), 0)

  let q_over = "SELECT g, SUM(v) AS sv FROM topk_stream GROUP BY g ORDER BY g ASC LIMIT 5 OFFSET 100"
  let r_over = r10_topk_assert_all(db, q_over, ordered=true)
  assert_eq(r_over.rows.length(), 0)

  let q_cnt = "SELECT g, COUNT(*) AS c, SUM(v) AS sv FROM topk_stream GROUP BY g ORDER BY g ASC LIMIT 5 OFFSET 1"
  let r_cnt = r10_topk_assert_all(db, q_cnt, ordered=true)
  assert_eq(r_cnt.rows.length(), 5)
  assert_true(@types.value_equiv(r_cnt.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r_cnt.rows[4][0], Int(6)))
}

///|
test "Round 10: Top-K projection above sort (all-slot pushdown vs non-slot full evaluation)" {
  let db = r10_topk_setup()
  let r_slots = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_basic ORDER BY k DESC LIMIT 5",
    ordered=true,
  )
  r10_topk_expect_ints(r_slots, [8, 5, 1, 10, 3])

  let r_expr = r10_topk_assert_all(
    db,
    "SELECT id, k * 2 FROM topk_basic ORDER BY k DESC LIMIT 5",
    ordered=true,
  )
  assert_eq(r_expr.rows.length(), 5)
  assert_true(@types.value_equiv(r_expr.rows[0][0], Int(8)))
  assert_true(@types.value_equiv(r_expr.rows[0][1], Int(100)))
  assert_true(@types.value_equiv(r_expr.rows[4][0], Int(3)))
  assert_true(@types.value_equiv(r_expr.rows[4][1], Int(40)))

  let q_div = "SELECT id, 100 / (k - 3) FROM topk_div ORDER BY k DESC LIMIT 3"
  let err0 = try {
    let _ = db.query_with_level(q_div, O0_Baseline)
    ""
  } catch {
    e => e.message()
  }
  assert_true(err0.contains("Division by zero"))
  let err7 = try {
    let _ = db.query_with_level(q_div, O7_HolisticFusion)
    ""
  } catch {
    e => e.message()
  }
  assert_true(err7.contains("Division by zero"))

  let r_safe = r10_topk_assert_all(
    db,
    "SELECT id, 100 / (k - 3) FROM topk_div WHERE k <> 3 ORDER BY k DESC LIMIT 3",
    ordered=true,
  )
  assert_eq(r_safe.rows.length(), 3)
  assert_true(@types.value_equiv(r_safe.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_safe.rows[0][1], Int(14)))
  assert_true(@types.value_equiv(r_safe.rows[1][0], Int(4)))
  assert_true(@types.value_equiv(r_safe.rows[1][1], Int(20)))
  assert_true(@types.value_equiv(r_safe.rows[2][0], Int(6)))
  assert_true(@types.value_equiv(r_safe.rows[2][1], Int(25)))
}

///|
test "Round 10: Top-K negative offset/limit defense (direct PLimit(PSort) and sort_limit_set_op_rows)" {
  let db = r10_topk_setup()
  let stats = @types.ExecStats::new()
  let rows : Array[Array[@types.Value]] = [
    [Int(1)],
    [Int(2)],
    [Int(3)],
    [Int(4)],
    [Int(5)],
    [Int(6)],
  ]
  let r_neg_off = @exec.sort_limit_set_op_rows(rows, [], Some(5), -1, stats)
  assert_eq(r_neg_off.length(), 5)
  assert_true(@types.value_equiv(r_neg_off[0][0], Int(1)))
  assert_true(@types.value_equiv(r_neg_off[4][0], Int(5)))
  let r_neg_off2 = @exec.sort_limit_set_op_rows(rows, [], Some(3), -10, stats)
  assert_eq(r_neg_off2.length(), 3)
  let r_neg_lim = @exec.sort_limit_set_op_rows(rows, [], Some(-1), 0, stats)
  assert_eq(r_neg_lim.length(), 0)
  let r_none = @exec.sort_limit_set_op_rows(rows, [], None, -1, stats)
  assert_eq(r_none.length(), 6)

  let zc = @plan.PlanCost::zero()
  let sort_items : Array[@plan.PSortItem] = [
    { expr: @plan.PExpr::PSlot(1), asc: true, },
  ]
  for use_col in [true, false] {
    let scan = @plan.PhysicalPlan::PSeqScan(
      table_name="topk_basic",
      table_alias="topk_basic",
      col_indices=[0, 1],
      pushed_preds=[],
      scan_range=None,
      use_columnar=use_col,
      cost=zc,
    )
    let sorted = @plan.PhysicalPlan::PSort(
      input=scan,
      items=sort_items,
      cost=zc,
    )
    let plan_neg_off = @plan.PhysicalPlan::PLimit(
      input=sorted,
      limit=Some(5),
      offset=-1,
      cost=zc,
    )
    let res_neg_off = @exec.execute_physical(
      plan_neg_off,
      ["id", "k"],
      db.catalog,
    )
    r10_topk_expect_ints(res_neg_off, [7, 2, 4, 9, 3])

    let plan_neg_lim = @plan.PhysicalPlan::PLimit(
      input=sorted,
      limit=Some(-1),
      offset=0,
      cost=zc,
    )
    let res_neg_lim = @exec.execute_physical(
      plan_neg_lim,
      ["id", "k"],
      db.catalog,
    )
    assert_eq(res_neg_lim.rows.length(), 0)
  }
}

///|
test "Round 10: Top-K empty input and single-row boundaries" {
  let db = r10_topk_setup()
  let r_empty = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_empty ORDER BY k ASC LIMIT 5",
    ordered=true,
  )
  assert_eq(r_empty.rows.length(), 0)
  let r_empty0 = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_empty ORDER BY k DESC LIMIT 0",
    ordered=true,
  )
  assert_eq(r_empty0.rows.length(), 0)

  let r_one0 = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_one ORDER BY k ASC LIMIT 0",
    ordered=true,
  )
  assert_eq(r_one0.rows.length(), 0)
  let r_one1 = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_one ORDER BY k ASC LIMIT 1",
    ordered=true,
  )
  r10_topk_expect_ints(r_one1, [1])
  let r_one5 = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_one ORDER BY k ASC LIMIT 5",
    ordered=true,
  )
  r10_topk_expect_ints(r_one5, [1])
  let r_one_off = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_one ORDER BY k ASC LIMIT 1 OFFSET 1",
    ordered=true,
  )
  assert_eq(r_one_off.rows.length(), 0)
  let r_one_desc = r10_topk_assert_all(
    db,
    "SELECT id, k FROM topk_one ORDER BY k DESC LIMIT 1 OFFSET 0",
    ordered=true,
  )
  r10_topk_expect_ints(r_one_desc, [1])

  let q_psort_one = "SELECT id, k FROM topk_one ORDER BY k ASC"
  let r_one_all = r10_topk_assert_all(db, q_psort_one, ordered=true)
  assert_eq(r_one_all.rows.length(), 1)
  assert_eq(
    db.query_with_level(q_psort_one, O7_HolisticFusion).stats.sort_comparisons,
    0,
  )
  let q_psort_empty = "SELECT id, k FROM topk_empty ORDER BY k ASC"
  let r_empty_all = r10_topk_assert_all(db, q_psort_empty, ordered=true)
  assert_eq(r_empty_all.rows.length(), 0)
  assert_eq(
    db.query_with_level(q_psort_empty, O7_HolisticFusion).stats.sort_comparisons,
    0,
  )
}

///|
test "Round 10: Top-K set-op compound tail (UNION ALL ties/NULL, UNION distinct, negative offset)" {
  let db = r10_topk_setup()
  let q_union_all = "SELECT x, tag FROM topk_u1 UNION ALL SELECT x, tag FROM topk_u2 ORDER BY x DESC LIMIT 5 OFFSET 2"
  let r_ua = r10_topk_assert_all(db, q_union_all, ordered=true)
  assert_eq(r_ua.rows.length(), 5)
  assert_true(@types.value_equiv(r_ua.rows[0][0], Int(4)))
  assert_true(@types.value_equiv(r_ua.rows[0][1], Str("f")))
  assert_true(@types.value_equiv(r_ua.rows[1][0], Int(3)))
  assert_true(@types.value_equiv(r_ua.rows[1][1], Str("d")))
  assert_true(@types.value_equiv(r_ua.rows[2][0], Int(2)))
  assert_true(@types.value_equiv(r_ua.rows[2][1], Str("b")))
  assert_true(@types.value_equiv(r_ua.rows[3][0], Int(2)))
  assert_true(@types.value_equiv(r_ua.rows[3][1], Str("c")))
  assert_true(@types.value_equiv(r_ua.rows[4][0], Int(2)))
  assert_true(@types.value_equiv(r_ua.rows[4][1], Str("e")))

  let q_union_asc = "SELECT x, tag FROM topk_u1 UNION ALL SELECT x, tag FROM topk_u2 ORDER BY x ASC LIMIT 4 OFFSET 1"
  let r_ua_asc = r10_topk_assert_all(db, q_union_asc, ordered=true)
  assert_eq(r_ua_asc.rows.length(), 4)
  assert_true(@types.value_equiv(r_ua_asc.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_ua_asc.rows[0][1], Str("g")))
  assert_true(@types.value_equiv(r_ua_asc.rows[1][0], Int(2)))
  assert_true(@types.value_equiv(r_ua_asc.rows[1][1], Str("b")))
  assert_true(@types.value_equiv(r_ua_asc.rows[2][0], Int(2)))
  assert_true(@types.value_equiv(r_ua_asc.rows[2][1], Str("c")))
  assert_true(@types.value_equiv(r_ua_asc.rows[3][0], Int(2)))
  assert_true(@types.value_equiv(r_ua_asc.rows[3][1], Str("e")))

  let q_union = "SELECT x FROM topk_u1 UNION SELECT x FROM topk_u2 ORDER BY x DESC LIMIT 3 OFFSET 1"
  let r_u = r10_topk_assert_all(db, q_union, ordered=true)
  assert_eq(r_u.rows.length(), 3)
  assert_true(@types.value_equiv(r_u.rows[0][0], Int(4)))
  assert_true(@types.value_equiv(r_u.rows[1][0], Int(3)))
  assert_true(@types.value_equiv(r_u.rows[2][0], Int(2)))

  let stats = @types.ExecStats::new()
  let rows : Array[Array[@types.Value]] = [
    [Int(2), Str("b")],
    [Int(1), Str("a")],
    [Int(2), Str("c")],
    [Null, Str("n")],
  ]
  let order_by : Array[@plan.SetOpOrderItem] = [{ col_idx: 0, asc: false, }]
  let r_direct = @exec.sort_limit_set_op_rows(
    rows,
    order_by,
    Some(3),
    -1,
    stats,
  )
  assert_eq(r_direct.length(), 3)
  assert_true(r_direct[0][0] is Null)
  assert_true(@types.value_equiv(r_direct[1][1], Str("b")))
  assert_true(@types.value_equiv(r_direct[2][1], Str("c")))
}

///|
test "Round 10: Top-K O7/O8 work equivalence, EXPLAIN labels, and telemetry work drop vs O0" {
  let db = r10_topk_setup()
  let q = "SELECT id, k FROM topk_big ORDER BY k ASC, id ASC LIMIT 5"
  let r0 = db.query_with_level(q, O0_Baseline)
  let r7 = db.query_with_level(q, O7_HolisticFusion)
  let r8 = db.query_with_level(q, O8_CompiledPipeline)
  assert_true(@types.results_equiv(r0, r7, ordered=true))
  assert_true(@types.results_equiv(r0, r8, ordered=true))
  assert_eq(r8.stats.total_work(), r7.stats.total_work())
  assert_eq(r8.stats.logical_work(), r7.stats.logical_work())
  assert_eq(r7.stats.sort_comparisons, @types.valid_word_count(200))
  assert_true(r0.stats.sort_comparisons > r7.stats.sort_comparisons)
  assert_true(r7.stats.total_work() < r0.stats.total_work())
  let exp7 = db.explain(q, level=O7_HolisticFusion)
  assert_true(exp7.contains("SortExec"))
  assert_true(exp7.contains("LimitExec"))
  assert_true(!exp7.contains("TopKExec"))
  let exp7_an = db.explain(q, level=O7_HolisticFusion, analyze=true)
  assert_true(exp7_an.contains("Execution Stats"))

  let qa = "SELECT g, SUM(v) AS sv FROM topk_big GROUP BY g ORDER BY sv DESC, g ASC LIMIT 5"
  let ra0 = db.query_with_level(qa, O0_Baseline)
  let ra7 = db.query_with_level(qa, O7_HolisticFusion)
  let ra8 = db.query_with_level(qa, O8_CompiledPipeline)
  assert_true(@types.results_equiv(ra0, ra7, ordered=true))
  assert_true(@types.results_equiv(ra0, ra8, ordered=true))
  assert_eq(ra8.stats.total_work(), ra7.stats.total_work())
  assert_eq(ra8.stats.logical_work(), ra7.stats.logical_work())
  let expa = db.explain(qa, level=O7_HolisticFusion)
  assert_true(expa.contains("SortExec"))
  assert_true(expa.contains("LimitExec"))

  let qs = "SELECT g, SUM(v) AS sv FROM topk_stream GROUP BY g ORDER BY g ASC LIMIT 10 OFFSET 2"
  let rs0 = db.query_with_level(qs, O0_Baseline)
  let rs7 = db.query_with_level(qs, O7_HolisticFusion)
  let rs8 = db.query_with_level(qs, O8_CompiledPipeline)
  assert_true(@types.results_equiv(rs0, rs7, ordered=true))
  assert_true(@types.results_equiv(rs0, rs8, ordered=true))
  assert_eq(rs8.stats.total_work(), rs7.stats.total_work())
  assert_eq(rs8.stats.logical_work(), rs7.stats.logical_work())
  let exps = db.explain(qs, level=O7_HolisticFusion)
  assert_true(exps.contains("StreamAggregate"))
  assert_true(exps.contains("topk=12"))
  assert_true(!exps.contains("SortExec"))
}
