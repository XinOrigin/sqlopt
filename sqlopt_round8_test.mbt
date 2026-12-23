///|
/// Round 8 (`O7_HolisticFusion` + `ColIndex` + Sorted `StrCol` + Unboxed `HAVING`/Top-K) Deep Audit:
/// 1. `ColIndex` unit matrix (`DenseIdentityPK`, `UniqueDirect`, `MultiCSR`, `NoIndex`),
///    1-row & `INT32_MIN`/`INT32_MAX` boundary PKs, and `INSERT INTO` cache invalidation.
/// 2. Lexicographically sorted `StrCol` dictionary (`PStrCmp` `<, <=, >, >=` across below-min,
///    exact, between, above-max, and `NULL`s), `MIN(str)`/`MAX(str)` (incl. all-`NULL` group),
///    and `ORDER BY str ASC`/`DESC`.
/// 3. `LProbePK` 3-hop PK chains, `scan_range` on PK leaf, `LEFT JOIN` to PK table
///    (unmatched + `ON`-predicate rejected), and `GUniqueDirect1`/`GUniqueDirect2` with empty CSR runs.
/// 4. Unboxed `HAVING` (`COUNT(*) >= k`, `SUM(x) > c` on all-`NULL` group -> 3VL false,
///    `AND`/`OR`, `IS NULL`/`IS NOT NULL`) and Bounded Top-K (`ORDER BY ... LIMIT k OFFSET m`
///    with multi-way ties and `ng > 64`).
/// 5. Honest `ExecStats` (`logical_work() >= total_work()`, `logical_hash_probes > 0` on joins)
///    and exact `O0_Baseline === ... === O7_HolisticFusion` equivalence across all tests.

///|
fn r8_assert_equiv_all(
  db0 : @sqlopt.Database,
  db7 : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db0.query(sql_text)
  let r7 = db7.query(sql_text)
  assert_true(@types.results_equiv(r0, r7, ordered~))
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
      @types.results_equiv(r0, db7.query_with_level(sql_text, lv), ordered~),
    )
  }
  r7
}

///|
fn r8_assert_holistic_compiled(
  db7 : @sqlopt.Database,
  sql_text : String,
) -> Unit raise {
  let sel = @sql.parse_select_sql(sql_text)
  let bound = @plan.bind_select(db7.catalog, sel)
  let opt = @optimizer.optimize_bound(
    bound,
    db7.catalog,
    db7.stats,
    O7_HolisticFusion,
  )
  match opt.physical {
    PVectorTier(prog=Some(_), ..) => ()
    _ =>
      fail(
        "Expected O7 HolisticProgram compilation for: " +
        sql_text +
        "\nPlan:\n" +
        @plan.format_physical_plan(opt.physical),
      )
  }
}

///|
test "Round 8: ColIndex unit matrix (DenseIdentityPK, UniqueDirect, MultiCSR, NoIndex) & INSERT invalidation" {
  // 1. Direct `ColTable.indexes` classification across all 4 variants on a 6-column table
  let tbl = @types.Table::new("idx_matrix", [
    { name: "pk_pos", col_type: TInt, nullable: false, },
    { name: "pk_neg", col_type: TInt, nullable: false, },
    { name: "uq_perm", col_type: TInt, nullable: false, },
    { name: "csr_dups", col_type: TInt, nullable: false, },
    { name: "unsorted_dups", col_type: TInt, nullable: false, },
    { name: "nullable_sorted", col_type: TInt, nullable: true, },
  ])
  tbl.insert_row([Int(10), Int(-5), Int(30), Int(5), Int(20), Int(1)])
  tbl.insert_row([Int(11), Int(-4), Int(10), Int(5), Int(10), Int(2)])
  tbl.insert_row([Int(12), Int(-3), Int(25), Int(8), Int(20), Null])
  tbl.insert_row([Int(13), Int(-2), Int(15), Int(9), Int(15), Int(4)])

  let ct = tbl.ensure_col_store()
  assert_eq(ct.nrows, 4)

  // Col 0: positive DenseIdentityPK [10..13]
  assert_true(ct.sorted_asc[0])
  match ct.indexes[0] {
    DenseIdentityPK(min_key=10, max_key=13) => ()
    _ => fail("Expected DenseIdentityPK(10..13) on pk_pos")
  }

  // Col 1: negative DenseIdentityPK [-5..-2]
  assert_true(ct.sorted_asc[1])
  match ct.indexes[1] {
    DenseIdentityPK(min_key=-5, max_key=-2) => ()
    _ => fail("Expected DenseIdentityPK(-5..-2) on pk_neg")
  }

  // Col 2: UniqueDirect on permuted unique keys [30, 10, 25, 15] with gaps
  assert_true(!ct.sorted_asc[2])
  match ct.indexes[2] {
    UniqueDirect(min_key=10, max_key=30, row_of_key~) => {
      assert_eq(row_of_key.length(), 21)
      assert_eq(row_of_key[0], 1)
      assert_eq(row_of_key[5], 3)
      assert_eq(row_of_key[15], 2)
      assert_eq(row_of_key[20], 0)
      // Unpopulated gap offsets must store -1
      assert_eq(row_of_key[1], -1)
      assert_eq(row_of_key[10], -1)
      assert_eq(row_of_key[19], -1)
    }
    _ => fail("Expected UniqueDirect(10..30) on uq_perm")
  }

  // Col 3: MultiCSR on sorted duplicates [5, 5, 8, 9] (with empty gap runs at 6, 7)
  assert_true(ct.sorted_asc[3])
  match ct.indexes[3] {
    MultiCSR(min_key=5, max_key=9, offsets~) => {
      assert_eq(offsets.length(), 6)
      assert_eq(offsets[0], 0)
      assert_eq(offsets[1], 2)
      assert_eq(offsets[2], 2)
      assert_eq(offsets[3], 2)
      assert_eq(offsets[4], 3)
      assert_eq(offsets[5], 4)
    }
    _ => fail("Expected MultiCSR(5..9) on csr_dups")
  }

  // Col 4: unsorted duplicates -> NoIndex
  assert_true(!ct.sorted_asc[4])
  assert_true(ct.indexes[4] is NoIndex)

  // Col 5: nullable column -> NoIndex
  assert_true(!ct.sorted_asc[5])
  assert_true(ct.indexes[5] is NoIndex)

  // Empty table -> NoIndex
  let empty_tbl = @types.Table::new("empty_pk", [
    { name: "id", col_type: TInt, nullable: false, },
  ])
  assert_true(empty_tbl.ensure_col_store().indexes[0] is NoIndex)

  // 2. 1-row positive, INT32_MIN (-2147483648), and INT32_MAX (2147483647) DenseIdentityPKs
  let i32_min = -0x7fffffff - 1
  let i32_max = 0x7fffffff
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let ext_setup =
    #|CREATE TABLE one_pos (id INT NOT NULL, v INT NOT NULL);
    #|CREATE TABLE one_min (id INT NOT NULL, v INT NOT NULL);
    #|CREATE TABLE one_max (id INT NOT NULL, v INT NOT NULL);
    #|CREATE TABLE probe_ext (k INT NOT NULL, tag INT NOT NULL);
    #|INSERT INTO one_pos VALUES (42, 100);
    #|INSERT INTO one_min VALUES (-2147483648, 200);
    #|INSERT INTO one_max VALUES (2147483647, 300);
    #|INSERT INTO probe_ext VALUES
    #|  (-2147483648, 1), (-2147483647, 2), (0, 3),
    #|  (42, 4), (2147483646, 5), (2147483647, 6);
    #|ANALYZE;
  let _ = db0.exec_script(ext_setup)
  let _ = db7.exec_script(ext_setup)

  match db7.catalog.get_table("one_pos") {
    Some(t) =>
      match t.ensure_col_store().indexes[0] {
        DenseIdentityPK(min_key=42, max_key=42) => ()
        _ => fail("Expected 1-row DenseIdentityPK(42..42)")
      }
    None => fail("Missing table one_pos")
  }
  match db7.catalog.get_table("one_min") {
    Some(t) =>
      match t.ensure_col_store().indexes[0] {
        DenseIdentityPK(min_key~, max_key~) => {
          assert_eq(min_key, i32_min)
          assert_eq(max_key, i32_min)
        }
        _ => fail("Expected 1-row DenseIdentityPK(INT32_MIN)")
      }
    None => fail("Missing table one_min")
  }
  match db7.catalog.get_table("one_max") {
    Some(t) =>
      match t.ensure_col_store().indexes[0] {
        DenseIdentityPK(min_key~, max_key~) => {
          assert_eq(min_key, i32_max)
          assert_eq(max_key, i32_max)
        }
        _ => fail("Expected 1-row DenseIdentityPK(INT32_MAX)")
      }
    None => fail("Missing table one_max")
  }

  let q_pos = "SELECT COUNT(*), SUM(p.tag + m.v) FROM probe_ext p JOIN one_pos m ON p.k = m.id"
  let q_min = "SELECT COUNT(*), SUM(p.tag + m.v) FROM probe_ext p JOIN one_min m ON p.k = m.id"
  let q_max = "SELECT COUNT(*), SUM(p.tag + m.v) FROM probe_ext p JOIN one_max m ON p.k = m.id"
  let r_pos = r8_assert_equiv_all(db0, db7, q_pos, ordered=false)
  let r_min = r8_assert_equiv_all(db0, db7, q_min, ordered=false)
  let r_max = r8_assert_equiv_all(db0, db7, q_max, ordered=false)
  assert_true(@types.row_equiv(r_pos.rows[0], [Int(1), Int(104)]))
  assert_true(@types.row_equiv(r_min.rows[0], [Int(1), Int(201)]))
  assert_true(@types.row_equiv(r_max.rows[0], [Int(1), Int(306)]))

  // 3. Cache invalidation & ColIndex state transitions across INSERT INTO:
  //    DenseIdentityPK -> UniqueDirect -> MultiCSR -> NoIndex
  let dyn_setup =
    #|CREATE TABLE dyn_dim (id INT NOT NULL, weight INT NOT NULL);
    #|CREATE TABLE dyn_fact (fid INT NOT NULL, fk INT NOT NULL);
    #|INSERT INTO dyn_dim VALUES (1, 10), (2, 20), (3, 30);
    #|INSERT INTO dyn_fact VALUES (1, 1), (2, 2), (3, 10), (4, 99);
    #|ANALYZE;
  let _ = db0.exec_script(dyn_setup)
  let _ = db7.exec_script(dyn_setup)
  let dyn_tbl = match db7.catalog.get_table("dyn_dim") {
    Some(t) => t
    None => fail("Missing table dyn_dim")
  }
  match dyn_tbl.ensure_col_store().indexes[0] {
    DenseIdentityPK(min_key=1, max_key=3) => ()
    _ => fail("Expected initial DenseIdentityPK(1..3)")
  }
  let q_dyn = "SELECT COUNT(*), SUM(d.weight) FROM dyn_fact f JOIN dyn_dim d ON f.fk = d.id"
  r8_assert_holistic_compiled(db7, q_dyn)
  let rd1 = r8_assert_equiv_all(db0, db7, q_dyn, ordered=false)
  assert_true(@types.row_equiv(rd1.rows[0], [Int(2), Int(30)]))

  // Transition 1: gap key (10) -> col_store invalidated (None) -> UniqueDirect(1..10)
  let _ = db0.exec_script("INSERT INTO dyn_dim VALUES (10, 100);")
  let _ = db7.exec_script("INSERT INTO dyn_dim VALUES (10, 100);")
  assert_true(dyn_tbl.col_store is None)
  match dyn_tbl.ensure_col_store().indexes[0] {
    UniqueDirect(min_key=1, max_key=10, ..) => ()
    _ => fail("Expected UniqueDirect(1..10) after gap INSERT")
  }
  let rd2 = r8_assert_equiv_all(db0, db7, q_dyn, ordered=false)
  assert_true(@types.row_equiv(rd2.rows[0], [Int(3), Int(130)]))

  // Transition 2: sorted duplicate key (10) -> MultiCSR(1..10)
  let _ = db0.exec_script("INSERT INTO dyn_dim VALUES (10, 50);\nANALYZE;")
  let _ = db7.exec_script("INSERT INTO dyn_dim VALUES (10, 50);\nANALYZE;")
  match dyn_tbl.ensure_col_store().indexes[0] {
    MultiCSR(min_key=1, max_key=10, ..) => ()
    _ => fail("Expected MultiCSR(1..10) after sorted duplicate INSERT")
  }
  let rd3 = r8_assert_equiv_all(db0, db7, q_dyn, ordered=false)
  assert_true(@types.row_equiv(rd3.rows[0], [Int(4), Int(180)]))

  // Transition 3: out-of-order duplicate key (2) -> NoIndex
  let _ = db0.exec_script("INSERT INTO dyn_dim VALUES (2, 5);")
  let _ = db7.exec_script("INSERT INTO dyn_dim VALUES (2, 5);")
  assert_true(dyn_tbl.col_store is None)
  assert_true(dyn_tbl.ensure_col_store().indexes[0] is NoIndex)
  let rd4 = r8_assert_equiv_all(db0, db7, q_dyn, ordered=false)
  assert_true(@types.row_equiv(rd4.rows[0], [Int(5), Int(185)]))
}

///|
test "Round 8: Sorted StrCol dictionary, PStrCmp (<, <=, >, >=) with NULLs, MIN/MAX(str) & ORDER BY str" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let ddl = "CREATE TABLE str_items (id INT NOT NULL, grp INT NOT NULL, code TEXT, cat TEXT NOT NULL);"
  let _ = db0.exec_script(ddl)
  let _ = db7.exec_script(ddl)

  // Populate 96 rows across 2 SWAR 64-row blocks:
  // - Rows 0..59: unsorted insertion order ('ZEBRA', 'B', 'MANGO', 'AA', 'DELTA', 'BETA') + periodic NULLs
  //   (specifically includes 'AA' vs 'B' to guard lexical order over shortlex!)
  // - Rows 60..63: grp = 9 with ALL `code = NULL` (tests all-NULL group MIN/MAX -> NULL!)
  // - Rows 64..95: entire second 64-row block uniform `code = 'MANGO'`, `cat = 'MANGO'`, `grp = 3`
  //   (exercises `StrDictBloom.single_did_w` block-level synopsis in `BPStrCmp`!)
  let raw_codes = ["'ZEBRA'", "'B'", "'MANGO'", "'AA'", "'DELTA'", "'BETA'"]
  let raw_cats = ["'ZEBRA'", "'B'", "'AA'", "'DELTA'", "'MANGO'"]
  let sb = StringBuilder()
  sb.write_string("INSERT INTO str_items VALUES ")
  for r in 0..<96 {
    if r > 0 {
      sb.write_string(", ")
    }
    if r < 60 {
      let grp = r % 3
      let code_s = if r % 7 == 0 { "NULL" } else { raw_codes[r % 6] }
      let cat_s = raw_cats[r % 5]
      sb.write_string(
        "(" +
        r.to_string() +
        ", " +
        grp.to_string() +
        ", " +
        code_s +
        ", " +
        cat_s +
        ")",
      )
    } else if r < 64 {
      sb.write_string("(" + r.to_string() + ", 9, NULL, 'MANGO')")
    } else {
      sb.write_string("(" + r.to_string() + ", 3, 'MANGO', 'MANGO')")
    }
  }
  sb.write_string(";\nANALYZE;")
  let _ = db0.exec_script(sb.to_string())
  let _ = db7.exec_script(sb.to_string())

  // 1. Verify `StrCol.dict_vals` is sorted in strict ascending lexicographical order
  let st_tbl = match db7.catalog.get_table("str_items") {
    Some(t) => t
    None => fail("Missing table str_items")
  }
  let sct = st_tbl.ensure_col_store()
  match sct.cols[2] {
    StrCol(dict_vals~, has_nulls=true, ..) =>
      assert_eq(dict_vals, ["AA", "B", "BETA", "DELTA", "MANGO", "ZEBRA"])
    _ => fail("Expected nullable StrCol on str_items.code")
  }

  // 2. `PStrCmp` (`<, <=, >, >=`) across below-min, exact match, between entries, above-max, & commuted literals
  let non_null_total = db0.query(
      "SELECT COUNT(*) FROM str_items WHERE code IS NOT NULL",
    ).rows[0][0]
  assert_true(@types.value_equiv(non_null_total, Int(83)))

  let range_preds = [
    // Below minimum ('A0' < 'AA')
    ("code < 'A0'", Some(0)),
    ("code <= 'A0'", Some(0)),
    ("code > 'A0'", Some(83)),
    ("code >= 'A0'", Some(83)),
    // Exact minimum ('AA'), shortlex boundary ('B'), and maximum ('ZEBRA')
    ("code < 'AA'", Some(0)),
    ("code <= 'AA'", None),
    ("code > 'AA'", None),
    ("code >= 'AA'", Some(83)),
    ("code < 'B'", None),
    ("code <= 'B'", None),
    ("code > 'B'", None),
    ("code >= 'B'", None),
    ("code < 'ZEBRA'", None),
    ("code <= 'ZEBRA'", Some(83)),
    ("code > 'ZEBRA'", Some(0)),
    ("code >= 'ZEBRA'", None),
    // Strictly between dictionary entries ('C' between 'BETA' and 'DELTA'; 'N' between 'MANGO' and 'ZEBRA')
    ("code < 'C'", None),
    ("code <= 'C'", None),
    ("code > 'C'", None),
    ("code >= 'C'", None),
    // Commuted literals ('lit' op col)
    ("'C' < code", None),
    ("'N' >= code", None),
    // Above maximum ('ZZZ' > 'ZEBRA') — must exclude NULL rows under ANSI 3VL!
    ("code < 'ZZZ'", Some(83)),
    ("code <= 'ZZZ'", Some(83)),
    ("code > 'ZZZ'", Some(0)),
    ("code >= 'ZZZ'", Some(0)),
  ]
  for item in range_preds {
    let q = "SELECT COUNT(*), MIN(code), MAX(code) FROM str_items WHERE " +
      item.0
    r8_assert_holistic_compiled(db7, q)
    let r7 = r8_assert_equiv_all(db0, db7, q, ordered=false)
    match item.1 {
      Some(expected_cnt) =>
        assert_true(@types.value_equiv(r7.rows[0][0], Int(expected_cnt)))
      None => ()
    }
  }

  // Verify `'AA'` vs `'B'` lexical boundary specifically: `code < 'B'` matches ONLY `'AA'`!
  let r_lt_b = db7.query(
    "SELECT MIN(code), MAX(code), COUNT(*) FROM str_items WHERE code < 'B'",
  )
  assert_true(@types.value_equiv(r_lt_b.rows[0][0], Str("AA")))
  assert_true(@types.value_equiv(r_lt_b.rows[0][1], Str("AA")))

  // 3. `MIN(str)` / `MAX(str)` including all-NULL group (`grp = 9`) and uniform block (`grp = 3`)
  let q_grp_mm = "SELECT grp, COUNT(*) AS ca, COUNT(code) AS cc, MIN(code) AS mn, MAX(code) AS mx FROM str_items GROUP BY grp ORDER BY grp ASC"
  r8_assert_holistic_compiled(db7, q_grp_mm)
  let r_mm = r8_assert_equiv_all(db0, db7, q_grp_mm, ordered=true)
  assert_eq(r_mm.rows.length(), 5)
  // Row 3 is grp = 3 (uniform 'MANGO'); Row 4 is grp = 9 (all-NULL group -> MIN/MAX must be Null!)
  assert_true(
    @types.row_equiv(r_mm.rows[3], [
      Int(3),
      Int(32),
      Int(32),
      Str("MANGO"),
      Str("MANGO"),
    ]),
  )
  assert_true(
    @types.row_equiv(r_mm.rows[4], [Int(9), Int(4), Int(0), Null, Null]),
  )

  // 4. `ORDER BY str ASC` and `ORDER BY str DESC` (non-null GStrDictDirect & nullable GStrDict1 + MIN/MAX slots)
  let q_cat_asc = "SELECT cat, COUNT(*), MIN(code), MAX(code) FROM str_items GROUP BY cat ORDER BY cat ASC"
  let q_cat_desc = "SELECT cat, COUNT(*), MIN(code), MAX(code) FROM str_items GROUP BY cat ORDER BY cat DESC"
  r8_assert_holistic_compiled(db7, q_cat_asc)
  r8_assert_holistic_compiled(db7, q_cat_desc)
  let r_ca = r8_assert_equiv_all(db0, db7, q_cat_asc, ordered=true)
  let r_cd = r8_assert_equiv_all(db0, db7, q_cat_desc, ordered=true)
  assert_eq(r_ca.rows.length(), 5)
  assert_true(@types.value_equiv(r_ca.rows[0][0], Str("AA")))
  assert_true(@types.value_equiv(r_ca.rows[1][0], Str("B")))
  assert_true(@types.value_equiv(r_ca.rows[4][0], Str("ZEBRA")))
  assert_true(@types.value_equiv(r_cd.rows[0][0], Str("ZEBRA")))
  assert_true(@types.value_equiv(r_cd.rows[3][0], Str("B")))
  assert_true(@types.value_equiv(r_cd.rows[4][0], Str("AA")))

  // Nullable group-by `ORDER BY code ASC` (NULLS LAST) and `ORDER BY code DESC` (NULLS FIRST)
  let q_code_asc = "SELECT code, COUNT(*) FROM str_items GROUP BY code ORDER BY code ASC"
  let q_code_desc = "SELECT code, COUNT(*) FROM str_items GROUP BY code ORDER BY code DESC"
  r8_assert_holistic_compiled(db7, q_code_asc)
  r8_assert_holistic_compiled(db7, q_code_desc)
  let r_na = r8_assert_equiv_all(db0, db7, q_code_asc, ordered=true)
  let r_nd = r8_assert_equiv_all(db0, db7, q_code_desc, ordered=true)
  assert_eq(r_na.rows.length(), 7)
  assert_true(@types.value_equiv(r_na.rows[0][0], Str("AA")))
  assert_true(r_na.rows[6][0] is Null)
  assert_true(r_nd.rows[0][0] is Null)
  assert_true(@types.value_equiv(r_nd.rows[1][0], Str("ZEBRA")))

  // Sort by MIN(code) ASC / MAX(code) DESC across groups (including NULL aggregate on grp = 9)
  let q_sort_min = "SELECT grp, MIN(code) AS mn FROM str_items GROUP BY grp ORDER BY mn ASC, grp ASC"
  let q_sort_max = "SELECT grp, MAX(code) AS mx FROM str_items GROUP BY grp ORDER BY mx DESC, grp ASC"
  r8_assert_holistic_compiled(db7, q_sort_min)
  r8_assert_holistic_compiled(db7, q_sort_max)
  let _ = r8_assert_equiv_all(db0, db7, q_sort_min, ordered=true)
  let _ = r8_assert_equiv_all(db0, db7, q_sort_max, ordered=true)
}

///|
test "Round 8: LProbePK 3-hop chain, PK scan_range, LEFT JOIN PK & GUniqueDirect1/2 with empty CSR runs" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let sb = StringBuilder()
  let ddl =
    #|CREATE TABLE pk_reg (rid INT NOT NULL, rname TEXT NOT NULL);
    #|CREATE TABLE pk_nat (nid INT NOT NULL, rid INT NOT NULL, nname TEXT NOT NULL);
    #|CREATE TABLE pk_cust (cid INT NOT NULL, nid INT NOT NULL, seg INT NOT NULL);
    #|CREATE TABLE pk_ord (oid INT NOT NULL, cid INT, status TEXT NOT NULL);
    #|CREATE TABLE pk_ord_nn (oid INT NOT NULL, cid INT NOT NULL, bucket INT NOT NULL);
    #|CREATE TABLE csr_line (oid INT NOT NULL, seq INT NOT NULL, amt FLOAT NOT NULL);
    #|INSERT INTO pk_reg VALUES (1, 'NORTH'), (2, 'SOUTH'), (3, 'EAST'), (4, 'WEST');
    #|INSERT INTO pk_nat VALUES
    #|  (130, 3, 'N_E1'), (100, 1, 'N_N1'), (120, 2, 'N_S1'),
    #|  (110, 1, 'N_N2'), (140, 4, 'N_W1');
  sb.write_string(ddl)

  // pk_cust: DenseIdentityPK 1000..1019 (20 rows), including gap nid=115 and out-of-range nid=999
  sb.write_string("\nINSERT INTO pk_cust VALUES ")
  let nids = [100, 110, 115, 120, 130, 140, 999]
  for i in 0..<20 {
    if i > 0 {
      sb.write_string(", ")
    }
    let cid = 1000 + i
    let nid = nids[i % 7]
    let seg = 1 + i % 3
    sb.write_string(
      "(" +
      cid.to_string() +
      ", " +
      nid.to_string() +
      ", " +
      seg.to_string() +
      ")",
    )
  }

  // pk_ord: 40 rows with nullable cid (NULL, valid 1000..1019, and out-of-range 9999)
  sb.write_string(";\nINSERT INTO pk_ord VALUES ")
  for o in 1..<=40 {
    if o > 1 {
      sb.write_string(", ")
    }
    let cid_s = if o % 9 == 0 {
      "NULL"
    } else if o % 11 == 0 {
      "9999"
    } else {
      (1000 + o % 20).to_string()
    }
    let st_s = if o % 2 == 0 { "'OPEN'" } else { "'CLOSED'" }
    sb.write_string("(" + o.to_string() + ", " + cid_s + ", " + st_s + ")")
  }

  // pk_ord_nn: DenseIdentityPK 1..30 with non-null cid & bucket (eligible for GUniqueDirect1/2!)
  sb.write_string(";\nINSERT INTO pk_ord_nn VALUES ")
  for o in 1..<=30 {
    if o > 1 {
      sb.write_string(", ")
    }
    let cid = 1000 + o % 20
    let bucket = o % 4
    sb.write_string(
      "(" +
      o.to_string() +
      ", " +
      cid.to_string() +
      ", " +
      bucket.to_string() +
      ")",
    )
  }

  // csr_line: sorted ascending by `oid` (MultiCSR / ClusteredCSR), leaving every `o % 3 == 0`
  // with ZERO rows (empty CSR runs `[offsets[d], offsets[d+1])` where `r_lo == r_hi`!)
  sb.write_string(";\nINSERT INTO csr_line VALUES ")
  let mut first_line = true
  for o in 1..<=30 {
    if o % 3 != 0 {
      let nlines = 1 + o % 3
      for s in 1..<=nlines {
        if !first_line {
          sb.write_string(", ")
        }
        first_line = false
        let amt_s = (o * 10 + s).to_string() + ".5"
        sb.write_string(
          "(" + o.to_string() + ", " + s.to_string() + ", " + amt_s + ")",
        )
      }
    }
  }
  sb.write_string(";\nANALYZE;")
  let _ = db0.exec_script(sb.to_string())
  let _ = db7.exec_script(sb.to_string())

  // Sanity-check physical ColIndex shapes on pk_reg (DenseIdentityPK), pk_nat (UniqueDirect), csr_line (MultiCSR)
  match db7.catalog.get_table("pk_nat") {
    Some(t) =>
      match t.ensure_col_store().indexes[0] {
        UniqueDirect(min_key=100, max_key=140, ..) => ()
        _ => fail("Expected UniqueDirect on pk_nat.nid")
      }
    None => fail("Missing pk_nat")
  }
  match db7.catalog.get_table("csr_line") {
    Some(t) =>
      match t.ensure_col_store().indexes[0] {
        MultiCSR(min_key=1, max_key=29, ..) => ()
        _ => fail("Expected MultiCSR on csr_line.oid")
      }
    None => fail("Missing csr_line")
  }

  // 1. 3-hop PK chain (`pk_ord -> pk_cust (Dense) -> pk_nat (UniqueDirect+gaps) -> pk_reg (Dense)`)
  let q_3hop =
    #|SELECT r.rname, COUNT(*) AS ocnt, SUM(c.seg) AS sum_seg
    #|FROM pk_ord o
    #|JOIN pk_cust c ON o.cid = c.cid
    #|JOIN pk_nat n ON c.nid = n.nid
    #|JOIN pk_reg r ON n.rid = r.rid
    #|WHERE o.status = 'OPEN' AND r.rname <> 'WEST'
    #|GROUP BY r.rname
    #|ORDER BY r.rname ASC
  r8_assert_holistic_compiled(db7, q_3hop)
  let r_3hop = r8_assert_equiv_all(db0, db7, q_3hop, ordered=true)
  assert_true(r_3hop.rows.length() > 0)

  // 3-hop PK chain + trailing LProbeCSR (`pk_ord_nn -> pk_cust -> pk_nat -> pk_reg -> csr_line`)
  let q_3hop_csr =
    #|SELECT r.rname, COUNT(*) AS lcnt, SUM(l.amt) AS rev
    #|FROM pk_ord_nn o
    #|JOIN pk_cust c ON o.cid = c.cid
    #|JOIN pk_nat n ON c.nid = n.nid
    #|JOIN pk_reg r ON n.rid = r.rid
    #|JOIN csr_line l ON o.oid = l.oid
    #|WHERE r.rid <= 3
    #|GROUP BY r.rname
    #|ORDER BY rev DESC
  r8_assert_holistic_compiled(db7, q_3hop_csr)
  let _ = r8_assert_equiv_all(db0, db7, q_3hop_csr, ordered=true)

  // 2. `scan_range` filter on PK leaf (`c.cid >= 1005 AND c.cid <= 1014` -> `pk_leaf.s0=5, e0=15`)
  let q_pk_range =
    #|SELECT c.seg, COUNT(*) AS cnt, MIN(o.oid), MAX(o.oid)
    #|FROM pk_ord o
    #|JOIN pk_cust c ON o.cid = c.cid
    #|WHERE c.cid >= 1005 AND c.cid <= 1014
    #|GROUP BY c.seg
    #|ORDER BY c.seg ASC
  r8_assert_holistic_compiled(db7, q_pk_range)
  let r_pkr = r8_assert_equiv_all(db0, db7, q_pk_range, ordered=true)
  assert_eq(r_pkr.rows.length(), 3)

  // 3. `LEFT JOIN` to PK table: unmatched NULL FK, out-of-range FK, UniqueDirect gap (115), & ON-pred rejected!
  let q_lj_uniq =
    #|SELECT c.seg, COUNT(*) AS all_c, COUNT(n.nid) AS matched_n, SUM(n.rid) AS sum_r, MIN(n.nname) AS min_n
    #|FROM pk_cust c
    #|LEFT JOIN pk_nat n ON c.nid = n.nid AND n.rid = 1
    #|GROUP BY c.seg
    #|ORDER BY c.seg ASC
  r8_assert_holistic_compiled(db7, q_lj_uniq)
  let r_lju = r8_assert_equiv_all(db0, db7, q_lj_uniq, ordered=true)
  assert_eq(r_lju.rows.length(), 3)

  let q_lj_dense =
    #|SELECT o.status, COUNT(*) AS all_o, COUNT(c.cid) AS seg2_c, SUM(c.seg) AS sum_seg
    #|FROM pk_ord o
    #|LEFT JOIN pk_cust c ON o.cid = c.cid AND c.seg = 2
    #|GROUP BY o.status
    #|ORDER BY o.status ASC
  r8_assert_holistic_compiled(db7, q_lj_dense)
  let _ = r8_assert_equiv_all(db0, db7, q_lj_dense, ordered=true)

  // 4. `GUniqueDirect1` & `GUniqueDirect2`: 1-col & 2-col GROUP BY with PK col and empty CSR runs!
  //    Orders with `oid % 3 == 0` have empty CSR runs and MUST NOT produce phantom 0-count groups!
  let q_gud1 =
    #|SELECT o.oid, COUNT(*) AS lcnt, SUM(l.amt) AS total_amt
    #|FROM pk_ord_nn o
    #|JOIN csr_line l ON o.oid = l.oid
    #|GROUP BY o.oid
    #|ORDER BY o.oid ASC
  r8_assert_holistic_compiled(db7, q_gud1)
  let r_g1 = r8_assert_equiv_all(db0, db7, q_gud1, ordered=true)
  assert_eq(r_g1.rows.length(), 20)

  // `GUniqueDirect2` with PK in slot 0, PK in slot 1, and cross-table `(o.oid, c.seg)` over LProbePK + LProbeCSR
  let q_gud2_a =
    #|SELECT o.oid, o.bucket, COUNT(*) AS lcnt, SUM(l.amt) AS total_amt
    #|FROM pk_ord_nn o
    #|JOIN csr_line l ON o.oid = l.oid
    #|GROUP BY o.oid, o.bucket
    #|ORDER BY total_amt ASC, o.oid ASC
  let q_gud2_b =
    #|SELECT o.bucket, o.oid, COUNT(*) AS lcnt, SUM(l.amt) AS total_amt
    #|FROM pk_ord_nn o
    #|JOIN csr_line l ON o.oid = l.oid
    #|GROUP BY o.bucket, o.oid
    #|ORDER BY total_amt DESC, o.oid ASC
  let q_gud2_cross =
    #|SELECT o.oid, c.seg, COUNT(*) AS lcnt, SUM(l.amt) AS total_amt
    #|FROM pk_ord_nn o
    #|JOIN pk_cust c ON o.cid = c.cid
    #|JOIN csr_line l ON o.oid = l.oid
    #|GROUP BY o.oid, c.seg
    #|ORDER BY total_amt DESC, o.oid ASC
  for q in [q_gud2_a, q_gud2_b, q_gud2_cross] {
    r8_assert_holistic_compiled(db7, q)
    let rg = r8_assert_equiv_all(db0, db7, q, ordered=true)
    assert_eq(rg.rows.length(), 20)
  }
  let q_gud2_keys =
    #|SELECT o.oid, o.bucket, COUNT(*) AS lcnt, SUM(l.amt) AS total_amt
    #|FROM pk_ord_nn o
    #|JOIN csr_line l ON o.oid = l.oid
    #|GROUP BY o.oid, o.bucket
    #|ORDER BY o.oid ASC, o.bucket ASC
  assert_eq(
    r8_assert_equiv_all(db0, db7, q_gud2_keys, ordered=true).rows.length(),
    20,
  )
}

///|
test "Round 8: Unboxed HAVING (3VL NULL SUM/AVG, AND/OR, IS NULL/IS NOT NULL) & Bounded Top-K (ng > 64 with ties)" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let hav_setup =
    #|CREATE TABLE hav_data (id INT NOT NULL, grp INT, x INT, y FLOAT, label TEXT);
    #|INSERT INTO hav_data VALUES
    #|  (1, 1, NULL, NULL, NULL), (2, 1, NULL, NULL, 'A'), (3, 1, NULL, NULL, NULL),
    #|  (4, 2, -20, -4.0, 'B'), (5, 2, 5, -2.0, 'B'),
    #|  (6, 3, 10, 8.0, 'C'), (7, 3, 20, 12.0, 'C'), (8, 3, NULL, NULL, 'C'),
    #|  (9, 4, 100, 50.0, 'D'),
    #|  (10, NULL, 7, 3.5, NULL), (11, NULL, 8, 4.5, NULL);
    #|ANALYZE;
  let _ = db0.exec_script(hav_setup)
  let _ = db7.exec_script(hav_setup)

  // 1A. `COUNT(*) >= k`
  let q_h1 = "SELECT grp, COUNT(*) AS cnt, SUM(x) AS sx FROM hav_data GROUP BY grp HAVING COUNT(*) >= 3 ORDER BY grp ASC"
  r8_assert_holistic_compiled(db7, q_h1)
  let rh1 = r8_assert_equiv_all(db0, db7, q_h1, ordered=true)
  assert_eq(rh1.rows.length(), 2)
  assert_true(@types.row_equiv(rh1.rows[0], [Int(1), Int(3), Null]))
  assert_true(@types.row_equiv(rh1.rows[1], [Int(3), Int(3), Int(30)]))

  // 1B. `SUM(x) > c` on all-NULL group (`grp = 1` has `SUM(x) = NULL` -> 3VL UNKNOWN -> filtered out!)
  let q_h2 = "SELECT grp, SUM(x) AS sx FROM hav_data GROUP BY grp HAVING SUM(x) > -100 ORDER BY grp ASC"
  r8_assert_holistic_compiled(db7, q_h2)
  let rh2 = r8_assert_equiv_all(db0, db7, q_h2, ordered=true)
  assert_eq(rh2.rows.length(), 4)
  for row in rh2.rows {
    assert_true(!@types.value_equiv(row[0], Int(1)))
  }

  // 1C. Commuted literal comparison (`25 <= SUM(x)`) + `AVG(y) > 0.0` (`AND`)
  let q_h3 = "SELECT grp, SUM(x) AS sx, AVG(y) AS ay FROM hav_data GROUP BY grp HAVING 25 <= SUM(x) AND AVG(y) > 0.0 ORDER BY grp ASC"
  r8_assert_holistic_compiled(db7, q_h3)
  let rh3 = r8_assert_equiv_all(db0, db7, q_h3, ordered=true)
  assert_eq(rh3.rows.length(), 2)

  // 1D. Compound `AND` / `OR` + `IS NULL` / `IS NOT NULL` on both aggregates and nullable group key
  let q_h4 =
    #|SELECT grp, COUNT(*) AS cnt, SUM(x) AS sx, MAX(label) AS ml
    #|FROM hav_data
    #|GROUP BY grp
    #|HAVING (SUM(x) IS NULL AND COUNT(*) >= 2) OR (grp IS NOT NULL AND SUM(x) < 0)
    #|ORDER BY grp ASC
  r8_assert_holistic_compiled(db7, q_h4)
  let rh4 = r8_assert_equiv_all(db0, db7, q_h4, ordered=true)
  assert_eq(rh4.rows.length(), 2)
  assert_true(@types.value_equiv(rh4.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(rh4.rows[1][0], Int(2)))

  let q_h5 =
    #|SELECT grp, COUNT(*) AS cnt, MAX(label) AS ml
    #|FROM hav_data
    #|GROUP BY grp
    #|HAVING grp IS NULL OR MAX(label) IS NULL
    #|ORDER BY cnt DESC
  r8_assert_holistic_compiled(db7, q_h5)
  let rh5 = r8_assert_equiv_all(db0, db7, q_h5, ordered=true)
  assert_eq(rh5.rows.length(), 1)
  assert_true(rh5.rows[0][0] is Null)

  // 1E. Empty-input ungrouped scalar `HAVING`: `COUNT(*) >= 1` -> 0 rows; `COUNT(*) = 0 AND SUM(x) IS NULL` -> 1 row!
  let q_h_empty_drop = "SELECT COUNT(*), SUM(x) FROM hav_data WHERE id > 9999 HAVING COUNT(*) >= 1"
  let q_h_empty_keep = "SELECT COUNT(*), SUM(x) FROM hav_data WHERE id > 9999 HAVING COUNT(*) = 0 AND SUM(x) IS NULL"
  r8_assert_holistic_compiled(db7, q_h_empty_drop)
  r8_assert_holistic_compiled(db7, q_h_empty_keep)
  assert_eq(
    r8_assert_equiv_all(db0, db7, q_h_empty_drop, ordered=false).rows.length(),
    0,
  )
  let rh_keep = r8_assert_equiv_all(db0, db7, q_h_empty_keep, ordered=false)
  assert_eq(rh_keep.rows.length(), 1)
  assert_true(@types.row_equiv(rh_keep.rows[0], [Int(0), Null]))

  // 2. Bounded Top-K (`ORDER BY ... LIMIT k OFFSET m` with multi-way ties and `ng = 150 > 64`)
  let tk_sb = StringBuilder()
  tk_sb.write_string(
    "CREATE TABLE topk_src (id INT NOT NULL, grp INT NOT NULL, uid INT NOT NULL, v INT, fv FLOAT);\nINSERT INTO topk_src VALUES ",
  )
  let mut tk_id = 1
  for g in 1..<=150 {
    if tk_id > 1 {
      tk_sb.write_string(", ")
    }
    let uid = g * 10
    let v_s = if g % 15 == 0 { "NULL" } else { (g % 12 * 10).to_string() }
    let fv_s = (g % 10 * 2).to_string() + ".5"
    tk_sb.write_string(
      "(" +
      tk_id.to_string() +
      ", " +
      g.to_string() +
      ", " +
      uid.to_string() +
      ", " +
      v_s +
      ", " +
      fv_s +
      ")",
    )
    tk_id += 1
    // Extra duplicate group rows for g = 1..12 so non-PK HashAgg (`ng = 150 > 64`) is exercised!
    if g <= 12 {
      tk_sb.write_string(
        ", (" + tk_id.to_string() + ", " + g.to_string() + ", 0, 5, 1.5)",
      )
      tk_id += 1
    }
  }
  tk_sb.write_string(";\nANALYZE;")
  let _ = db0.exec_script(tk_sb.to_string())
  let _ = db7.exec_script(tk_sb.to_string())

  // 2A. Single-slot Bounded Top-K (`HSSingleSlot`, `s_hi = 13 <= 64`, `ng = 150 > 64`) + group-key DESC Top-K
  let q_tk1 = "SELECT grp, COUNT(*) AS cnt, SUM(uid) AS su FROM topk_src GROUP BY grp ORDER BY su DESC LIMIT 8 OFFSET 5"
  r8_assert_holistic_compiled(db7, q_tk1)
  let rtk1 = r8_assert_equiv_all(db0, db7, q_tk1, ordered=true)
  assert_eq(rtk1.rows.length(), 8)
  assert_true(@types.value_equiv(rtk1.rows[0][0], Int(145)))
  assert_true(@types.value_equiv(rtk1.rows[7][0], Int(138)))
  let q_tk1_grp = "SELECT grp, COUNT(*) AS cnt, SUM(v) AS sv FROM topk_src GROUP BY grp ORDER BY grp DESC LIMIT 8 OFFSET 5"
  assert_eq(
    r8_assert_equiv_all(db0, db7, q_tk1_grp, ordered=true).rows.length(),
    8,
  )

  // 2B. Two-slot Bounded Top-K with 12-way ties + 10 NULL-sum groups (`DESC` -> NULLS FIRST, straddling OFFSET 6!)
  let q_tk2 = "SELECT grp, SUM(v) AS sv, COUNT(*) AS cnt FROM topk_src GROUP BY grp ORDER BY sv DESC, grp ASC LIMIT 12 OFFSET 6"
  r8_assert_holistic_compiled(db7, q_tk2)
  let rtk2 = r8_assert_equiv_all(db0, db7, q_tk2, ordered=true)
  assert_eq(rtk2.rows.length(), 12)
  // First 4 emitted rows (ranks 6..9) are the remaining 4 NULL-sum groups (105, 120, 135, 150); rank 10 is non-null!
  assert_true(rtk2.rows[0][1] is Null)
  assert_true(rtk2.rows[3][1] is Null)
  assert_true(!(rtk2.rows[4][1] is Null))

  // 2C. Two-slot Bounded Top-K `ASC` (`NULLS LAST`) with ties broken by `grp DESC` (`s_hi = 15 <= 64`, `ng = 150 > 64`)
  let q_tk3 = "SELECT grp, SUM(fv) AS sfv FROM topk_src GROUP BY grp ORDER BY sfv ASC, grp DESC LIMIT 9 OFFSET 6"
  r8_assert_holistic_compiled(db7, q_tk3)
  let rtk3 = r8_assert_equiv_all(db0, db7, q_tk3, ordered=true)
  assert_eq(rtk3.rows.length(), 9)

  // 2D. Large-offset Top-K (`s_hi = 75 > 64`, `ng = 150 > 64`, exercising full-group sort_by + slice) & OFFSET > ng
  let q_tk4 = "SELECT grp, SUM(fv) AS sfv FROM topk_src GROUP BY grp ORDER BY sfv DESC, grp ASC LIMIT 10 OFFSET 65"
  let q_tk_over = "SELECT grp, SUM(uid) AS su FROM topk_src GROUP BY grp ORDER BY su ASC LIMIT 5 OFFSET 200"
  r8_assert_holistic_compiled(db7, q_tk4)
  r8_assert_holistic_compiled(db7, q_tk_over)
  assert_eq(
    r8_assert_equiv_all(db0, db7, q_tk4, ordered=true).rows.length(),
    10,
  )
  assert_eq(
    r8_assert_equiv_all(db0, db7, q_tk_over, ordered=true).rows.length(),
    0,
  )

  // 2E. Unboxed HAVING + Bounded Top-K combined (`ng > 64` surviving HAVING)
  let q_tk_hav = "SELECT grp, SUM(v) AS sv FROM topk_src GROUP BY grp HAVING SUM(v) IS NOT NULL AND SUM(v) >= 20 ORDER BY sv DESC, grp ASC LIMIT 7 OFFSET 4"
  r8_assert_holistic_compiled(db7, q_tk_hav)
  assert_eq(
    r8_assert_equiv_all(db0, db7, q_tk_hav, ordered=true).rows.length(),
    7,
  )
}

///|
test "Round 8: Honest ExecStats invariants (logical_work >= total_work, logical_hash_probes > 0 on joins) & O0 === O7" {
  // 1. Verify across all 12 canonical TPC-H queries at scale=2 (`2,050` rows)
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=2)
  let (_, ref_res) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O0_Baseline,
    repeats=1,
  )
  let (s6, res6) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O6_LateMat,
    repeats=1,
    reference=Some(ref_res),
  )
  let (s7, res7) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O7_HolisticFusion,
    repeats=1,
    reference=Some(ref_res),
  )
  assert_true(s6.total_logical_work >= s6.total_work)
  assert_true(s7.total_logical_work >= s7.total_work)
  for i in 0..<res7.length() {
    let st6 = res6[i].stats
    let st7 = res7[i].stats
    assert_true(st6.total_work() > 0)
    assert_true(st6.logical_work() >= st6.total_work())
    assert_true(st7.total_work() > 0)
    assert_true(st7.logical_work() >= st7.total_work())
    assert_true(st7.logical_hash_probes > 0)
    assert_eq(st7.output_rows, res7[i].rows.length())
  }

  // 2. Verify across custom multi-index join queries exercising every O7 join kernel:
  //    LProbePK (inner + LEFT JOIN), LProbeCSR, LHashLookup (NoIndex), and LSemiAntiBits
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let sb = StringBuilder()
  let ddl =
    #|CREATE TABLE d_dense (dk INT NOT NULL, dname TEXT NOT NULL);
    #|CREATE TABLE d_uniq (uk INT NOT NULL, flag INT NOT NULL, uname TEXT NOT NULL);
    #|CREATE TABLE d_noidx (nk INT NOT NULL, mult INT NOT NULL);
    #|CREATE TABLE c_csr (dk INT NOT NULL, val FLOAT NOT NULL);
    #|CREATE TABLE f_probe (fid INT NOT NULL, dk INT NOT NULL, uk INT NOT NULL, nk INT NOT NULL, amt FLOAT NOT NULL);
  sb.write_string(ddl)
  sb.write_string("\nINSERT INTO d_dense VALUES ")
  for i in 1..<=16 {
    if i > 1 {
      sb.write_string(", ")
    }
    let dn = if i % 2 == 0 { "'EVEN'" } else { "'ODD'" }
    sb.write_string("(" + i.to_string() + ", " + dn + ")")
  }
  sb.write_string(";\nINSERT INTO d_uniq VALUES ")
  for i in 0..<16 {
    if i > 0 {
      sb.write_string(", ")
    }
    // Permuted non-contiguous unique keys: (15 - i) * 3 + 100
    let uk = (15 - i) * 3 + 100
    let fl = i % 2
    sb.write_string(
      "(" +
      uk.to_string() +
      ", " +
      fl.to_string() +
      ", 'U" +
      i.to_string() +
      "')",
    )
  }
  sb.write_string(
    ";\nINSERT INTO d_noidx VALUES (5, 2), (1, 3), (5, 4), (2, 1), (8, 5), (2, 6), (9, 2), (4, 3)",
  )
  sb.write_string(";\nINSERT INTO c_csr VALUES ")
  for i in 0..<80 {
    if i > 0 {
      sb.write_string(", ")
    }
    let dk = 1 + i * 16 / 80
    sb.write_string("(" + dk.to_string() + ", " + (i + 1).to_string() + ".25)")
  }
  // 128 probe rows spanning 2 full 64-row SWAR blocks
  sb.write_string(";\nINSERT INTO f_probe VALUES ")
  for r in 1..<=128 {
    if r > 1 {
      sb.write_string(", ")
    }
    let dk = 1 + r % 16
    let uk = 100 + r % 20 * 3
    let nk = 1 + r % 10
    sb.write_string(
      "(" +
      r.to_string() +
      ", " +
      dk.to_string() +
      ", " +
      uk.to_string() +
      ", " +
      nk.to_string() +
      ", " +
      (r * 2).to_string() +
      ".5)",
    )
  }
  sb.write_string(";\nANALYZE;")
  let _ = db0.exec_script(sb.to_string())
  let _ = db7.exec_script(sb.to_string())

  let join_queries = [
    // Inner 2-hop LProbePK (DenseIdentityPK + UniqueDirect)
    (
      "SELECT d.dname, COUNT(*), SUM(f.amt) FROM f_probe f JOIN d_dense d ON f.dk = d.dk JOIN d_uniq u ON f.uk = u.uk WHERE u.flag = 1 GROUP BY d.dname ORDER BY d.dname ASC",
      true,
    ),
    // LEFT JOIN LProbePK to UniqueDirect
    (
      "SELECT f.dk, COUNT(*), COUNT(u.uk) FROM f_probe f LEFT JOIN d_uniq u ON f.uk = u.uk AND u.flag = 1 GROUP BY f.dk ORDER BY f.dk ASC",
      true,
    ),
    // LProbeCSR 1:N join
    (
      "SELECT d.dname, COUNT(*), SUM(c.val) FROM d_dense d JOIN c_csr c ON d.dk = c.dk GROUP BY d.dname ORDER BY d.dname ASC",
      true,
    ),
    // LHashLookup on NoIndex duplicate-key dimension
    (
      "SELECT f.dk, COUNT(*), SUM(f.amt * n.mult) FROM f_probe f JOIN d_noidx n ON f.nk = n.nk GROUP BY f.dk ORDER BY f.dk ASC",
      true,
    ),
    // Correlated EXISTS -> SemiJoin (LSemiAntiBits)
    (
      "SELECT f.dk, COUNT(*), SUM(f.amt) FROM f_probe f WHERE EXISTS (SELECT 1 FROM d_uniq u WHERE u.uk = f.uk AND u.flag = 0) GROUP BY f.dk ORDER BY f.dk ASC",
      true,
    ),
    // Correlated NOT EXISTS -> AntiJoin (LSemiAntiBits)
    (
      "SELECT f.dk, COUNT(*), SUM(f.amt) FROM f_probe f WHERE NOT EXISTS (SELECT 1 FROM d_uniq u WHERE u.uk = f.uk AND u.flag = 1) GROUP BY f.dk ORDER BY f.dk ASC",
      true,
    ),
  ]

  for jq in join_queries {
    r8_assert_holistic_compiled(db7, jq.0)
    let r7 = r8_assert_equiv_all(db0, db7, jq.0, ordered=jq.1)
    assert_true(r7.stats.total_work() > 0)
    assert_true(r7.stats.logical_hash_probes > 0)
    assert_true(r7.stats.logical_work() >= r7.stats.total_work())
    assert_eq(r7.stats.output_rows, r7.rows.length())
  }
}
