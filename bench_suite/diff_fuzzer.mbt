///|
/// Randomized SQL Differential Fuzzing Harness (`O_k` vs `O0_Baseline` oracle).
/// Generates valid, adversarial SQL queries exercising `LEFT JOIN`, `INNER JOIN`,
/// comma `CROSS` joins, `EXISTS`/`NOT EXISTS`, `IN`/`NOT IN` (nullable & non-null),
/// string `<, <=, >, >=` (dictionary & unseen boundary literals), `COALESCE`,
/// `CASE WHEN`, `IS NULL`, 1-col & 2-col `GROUP BY`, `MIN`/`MAX`/`AVG`/`SUM`/`COUNT`,
/// `HAVING`, `DISTINCT`, and deterministic `ORDER BY ... LIMIT ... OFFSET`.

///|
/// Build a 315-row adversarial 4-table catalog exercising ALL 3 `ColIndex` variants
/// (`DenseIdentityPK`, `UniqueDirect`, `MultiCSR` + `ClusteredCSR`), multi-word 64-bit
/// SWAR validity bitmaps, 64-row ZoneMaps/`StrDictBloom` synopses, `NULL`s, orphan
/// foreign keys, `UniqueDirect` hole keys, zeros, negatives, and MCV skew:
/// - `t_dept`: 25 rows (1 SWAR block, `DenseIdentityPK(1..25)` on `d_id`, empty depts `4,11,18,24`)
/// - `t_emp`: 140 rows (3 SWAR blocks: `64+64+12`, `DenseIdentityPK(10..149)`, nullable FKs/tags, negatives, `0`)
/// - `t_proj`: 65 rows (2 SWAR blocks: `64+1`, `UniqueDirect(100..230)` step-2 PKs with gap at `164`)
/// - `t_task`: 85 rows (2 SWAR blocks: `64+21`, unsorted `UniqueDirect` `k_id` + clustered `MultiCSR(98..232)` `k_proj`)
pub fn build_adversarial_fuzz_catalog() -> (@types.Catalog, @stats.StatsCatalog) raise @types.SqlOptError {
  let cat = @types.Catalog::new()

  // 1. `t_dept` (25 rows, `DenseIdentityPK(min_key=1, max_key=25)` on `d_id`)
  let dept = cat.create_table("t_dept", [
    { name: "d_id", col_type: TInt, nullable: false, },
    { name: "d_code", col_type: TStr, nullable: false, },
    { name: "d_budget", col_type: TFloat, nullable: true, },
  ])
  let dept_codes = [
    "ENG", "RES", "OPS", "EMPTY_DEPT", "ENG", "CORE", "DATA", "OPS", "FIN", "ENG",
    "LEGAL", "INFRA", "QA", "SEC", "OPS", "ADMIN", "ENG", "EMPTY_DEPT", "CORE", "RES",
    "DATA", "FIN", "ENG", "ARCHIVE", "OPS",
  ]
  for i in 0..<25 {
    let did = i + 1
    let dbudget : @types.Value = if did == 2 ||
      did == 7 ||
      did == 12 ||
      did == 17 ||
      did == 22 {
      Null
    } else if did == 3 || did == 15 {
      Float(0.0)
    } else if did == 5 {
      Float(-25.0)
    } else if did == 13 {
      Float(-120.5)
    } else if did == 21 {
      Float(-0.75)
    } else {
      Float(50.0 + (i % 7).to_double() * 62.5)
    }
    dept.insert_row([Int(did), Str(dept_codes[i]), dbudget])
  }

  // Active department IDs (intentionally omits 4, 11, 18, 24 so empty depts stay unmatched)
  let active_depts = [
    1, 1, 2, 3, 5, 1, 6, 7, 8, 9, 10, 2, 12, 13, 14, 15, 3, 16, 17, 19, 20, 21, 22,
    23, 25,
  ]
  let emp_tags = [
    "ALPHA", "BETA", "A", "B", "C", "CORE", "DELTA", "GAMMA", "OMEGA", "ZETA",
  ]
  let orphan_depts = [99, 0, -5, 250]

  // 2. `t_emp` (140 rows = 3 SWAR 64-row blocks, `DenseIdentityPK(10..149)` on `e_id`)
  let emp = cat.create_table("t_emp", [
    { name: "e_id", col_type: TInt, nullable: false, },
    { name: "e_dept", col_type: TInt, nullable: true, },
    { name: "e_mgr", col_type: TInt, nullable: true, },
    { name: "e_sal", col_type: TInt, nullable: false, },
    { name: "e_tag", col_type: TStr, nullable: true, },
  ])
  for r in 0..<140 {
    let eid = 10 + r
    let edept : @types.Value = if r % 7 == 3 {
      Null
    } else if r % 19 == 4 {
      Int(orphan_depts[r / 19 % 4])
    } else {
      Int(active_depts[r % active_depts.length()])
    }
    let emgr : @types.Value = if r % 5 == 0 {
      Null
    } else if r % 17 == 2 {
      Int(if r % 2 == 0 { 999 } else { -3 })
    } else if r % 23 == 1 {
      Int(0)
    } else {
      Int(10 + r % 35)
    }
    let w = r >> 6
    let esal = if r % 13 == 6 {
      0
    } else if r % 15 == 8 {
      -40 + r % 4 * 15
    } else if w == 0 {
      30 + r % 12 * 10
    } else if w == 1 {
      80 + r % 15 * 20
    } else {
      400 + (r - 128) * 30
    }
    let etag : @types.Value = if r % 6 == 2 {
      Null
    } else if w == 2 {
      Str(if r % 2 == 0 { "OMEGA" } else { "ZETA" })
    } else {
      Str(emp_tags[r * 3 % emp_tags.length()])
    }
    emp.insert_row([Int(eid), edept, emgr, Int(esal), etag])
  }

  // 3. `t_proj` (65 rows = 2 SWAR blocks, `UniqueDirect(100..230)` non-contiguous PKs on `p_id`)
  let proj = cat.create_table("t_proj", [
    { name: "p_id", col_type: TInt, nullable: false, },
    { name: "p_dept", col_type: TInt, nullable: false, },
    { name: "p_lead", col_type: TInt, nullable: true, },
    { name: "p_prio", col_type: TInt, nullable: false, },
  ])
  for r in 0..<65 {
    let pid = 100 + r * 2 + (if r >= 32 { 2 } else { 0 })
    let pdept = if r == 11 {
      99
    } else if r == 29 {
      0
    } else if r == 53 {
      -2
    } else {
      active_depts[r % active_depts.length()]
    }
    let plead : @types.Value = if r % 6 == 2 || r == 64 {
      Null
    } else if r % 16 == 4 {
      Int(999)
    } else if r == 41 {
      Int(-1)
    } else {
      Int(10 + r * 5 % 130)
    }
    let pprio = r % 7 - 1
    proj.insert_row([Int(pid), Int(pdept), plead, Int(pprio)])
  }

  // 4. `t_task` (85 rows = 2 SWAR blocks; permuted `k_id` + clustered `k_proj` for `MultiCSR`)
  let task = cat.create_table("t_task", [
    { name: "k_id", col_type: TInt, nullable: false, },
    { name: "k_proj", col_type: TInt, nullable: false, },
    { name: "k_emp", col_type: TInt, nullable: true, },
    { name: "k_hours", col_type: TInt, nullable: false, },
  ])
  let mut cur_kp = 98
  for r in 0..<85 {
    let kid = 1 + (r * 37 + 11) % 85
    let kp = if r == 0 {
      98
    } else if r <= 2 {
      100
    } else if r == 3 {
      101
    } else if r == 4 {
      102
    } else if r >= 83 {
      232
    } else {
      let step = if r % 7 == 0 {
        6
      } else if r % 4 == 0 {
        4
      } else if r % 3 == 0 {
        2
      } else {
        0
      }
      let nxt = cur_kp + step
      if nxt > 228 {
        228
      } else {
        nxt
      }
    }
    cur_kp = kp
    let kemp : @types.Value = if r % 6 == 3 {
      Null
    } else if r % 21 == 5 {
      Int(999)
    } else if r == 47 {
      Int(-1)
    } else {
      Int(10 + r * 3 % 70)
    }
    let khours = if r % 11 == 4 {
      0
    } else if r % 17 == 9 {
      -2
    } else {
      1 + r * 5 % 24
    }
    task.insert_row([Int(kid), Int(kp), kemp, Int(khours)])
  }

  let stats = @stats.StatsCatalog::new()
  stats.analyze_catalog(cat)
  (cat, stats)
}

///|
fn mix_fuzz_seed(seed : UInt64) -> UInt64 {
  let mut z = seed + 0x9e3779b97f4a7c15UL
  z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9UL
  z = (z ^ (z >> 27)) * 0x94d049bb133111ebUL
  z ^ (z >> 31)
}

///|
/// Deterministically synthesize a rich SQL query from `seed` for QuickCheck differential testing.
/// Ensures >= 65% (~76-81%) of generated seeds compile to `Some(HolisticProgram)` at `O7_HolisticFusion`
/// while avoiding unjoined 3-way Cartesian products so 150 trials complete rapidly in `O0_Baseline`.
pub fn gen_fuzz_sql(seed : UInt64) -> String {
  let rng = DetRng::new(mix_fuzz_seed(seed))
  let shape = rng.range(0, 8)
  let lj_on_filter = rng.range(0, 2) == 0
  let from_sql = match shape {
    0 =>
      if lj_on_filter {
        "FROM t_dept d LEFT JOIN t_emp e ON d.d_id = e.e_dept AND e.e_sal >= 60"
      } else {
        "FROM t_dept d LEFT JOIN t_emp e ON d.d_id = e.e_dept"
      }
    1 => "FROM t_emp e LEFT JOIN t_dept d ON e.e_dept = d.d_id"
    2 => "FROM t_task k LEFT JOIN t_proj p ON k.k_proj = p.p_id"
    3 => "FROM t_dept d, t_proj p"
    4 =>
      "FROM t_dept d JOIN t_proj p ON d.d_id = p.p_dept JOIN t_task k ON p.p_id = k.k_proj"
    5 =>
      "FROM t_dept d JOIN t_proj p ON d.d_id = p.p_dept LEFT JOIN t_task k ON p.p_id = k.k_proj AND k.k_hours > 2"
    6 =>
      "FROM t_dept d JOIN t_proj p ON d.d_id = p.p_dept JOIN t_emp e ON p.p_lead = e.e_id"
    _ =>
      "FROM t_proj p JOIN t_task k ON p.p_id = k.k_proj AND p.p_prio <= 2 LEFT JOIN t_emp e ON k.k_emp = e.e_id"
  }

  let has_d = shape != 2 && shape != 7
  let has_e = shape == 0 || shape == 1 || shape == 6 || shape == 7
  let has_p = shape >= 2
  let has_k = shape == 2 || shape == 4 || shape == 5 || shape == 7

  // Non-outer tables eligible for pushdown-clean single-table WHERE filters
  let safe_d = shape == 0 ||
    shape == 3 ||
    shape == 4 ||
    shape == 5 ||
    shape == 6
  let safe_e = shape == 1 || shape == 6
  let safe_p = shape >= 3
  let safe_k = shape == 2 || shape == 4 || shape == 7

  let preds : Array[String] = []
  if shape == 3 {
    preds.push("d.d_id = p.p_dept")
  }

  let outer_trap = rng.range(0, 16) == 0
  if outer_trap {
    let tc = rng.range(0, 4)
    if shape == 0 {
      match tc {
        0 => preds.push("e.e_id IS NULL")
        1 => preds.push("COALESCE(e.e_sal, 999) > 250")
        2 => preds.push("(d.d_id = 4 OR e.e_sal > 150)")
        _ =>
          preds.push(
            "d.d_id NOT IN (SELECT e2.e_dept FROM t_emp e2 WHERE e2.e_sal > 220)",
          )
      }
    } else if shape == 1 {
      preds.push(
        if tc % 2 == 0 {
          "d.d_id IS NULL"
        } else {
          "COALESCE(d.d_budget, 999.0) > 400.0"
        },
      )
    } else if shape == 2 {
      preds.push(
        if tc % 2 == 0 {
          "p.p_id IS NULL"
        } else {
          "COALESCE(p.p_prio, 9) >= 3"
        },
      )
    } else if shape == 5 {
      preds.push(
        if tc % 2 == 0 {
          "k.k_id IS NULL"
        } else {
          "COALESCE(k.k_hours, 99) > 20"
        },
      )
    } else if shape == 7 {
      preds.push(
        if tc % 2 == 0 {
          "e.e_id IS NULL"
        } else {
          "COALESCE(e.e_sal, 500) >= 300"
        },
      )
    } else {
      preds.push(
        "d.d_id NOT IN (SELECT e2.e_dept FROM t_emp e2 WHERE e2.e_sal > 250)",
      )
    }
  } else {
    let p1 = rng.range(0, 12)
    if safe_e {
      match p1 {
        0 => preds.push("e.e_tag < 'GAMMA'")
        1 => preds.push("e.e_tag <= 'DELTA'")
        2 => preds.push("e.e_tag > 'BETA'")
        3 => preds.push("e.e_tag >= 'B'")
        4 => preds.push("'CORE' > e.e_tag")
        5 => preds.push("e.e_tag <> 'NEVER_SEEN'")
        6 => preds.push("e.e_dept IS NOT NULL")
        7 => preds.push("e.e_dept IS NULL")
        8 => preds.push("(e.e_sal > 120 OR e.e_tag IS NULL)")
        9 => preds.push("COALESCE(e.e_dept, e.e_mgr, -1) >= 0")
        10 => preds.push("e.e_id IN (10, 12, 25, 64, 65, 90, 128, 135)")
        _ => preds.push("e.e_tag NOT IN ('ZETA', 'OMEGA')")
      }
    } else if safe_d {
      match p1 {
        0 => preds.push("d.d_code < 'OPS'")
        1 => preds.push("d.d_code <= 'INFRA'")
        2 => preds.push("d.d_code > 'CORE'")
        3 => preds.push("d.d_code >= 'ENG'")
        4 => preds.push("'M' < d.d_code")
        5 => preds.push("d.d_code IN ('ENG', 'OPS', 'RES', 'CORE', 'DATA')")
        6 => preds.push("d.d_code NOT IN ('EMPTY_DEPT', 'ARCHIVE')")
        7 => preds.push("COALESCE(d.d_budget, -1.0) >= -50.0")
        8 => preds.push("d.d_budget >= 0.0")
        9 => preds.push("d.d_id <= 22")
        10 => preds.push("CASE WHEN d.d_code = 'ENG' THEN 1 ELSE 0 END = 0")
        _ => ()
      }
    }

    let p2 = rng.range(0, 8)
    if safe_p && p2 <= 3 {
      match p2 {
        0 => preds.push("p.p_id >= 108 AND p.p_id <= 220")
        1 => preds.push("p.p_prio >= 0")
        2 => preds.push("p.p_prio NOT IN (-1, 5)")
        _ => preds.push("p.p_lead IS NOT NULL")
      }
    } else if safe_k && p2 <= 2 {
      match p2 {
        0 => preds.push("k.k_proj >= 102 AND k.k_proj <= 216")
        1 => preds.push("k.k_hours >= 0")
        _ => preds.push("k.k_emp IS NOT NULL")
      }
    }

    // Correlated EXISTS/NOT EXISTS & IN/NOT IN subqueries on 2-table shapes
    // (unnest cleanly into SemiJoin/AntiJoin inside HolisticProgram!)
    let sq = rng.range(0, 9)
    if shape <= 3 && sq <= 3 {
      if safe_d {
        match sq {
          0 =>
            preds.push(
              "EXISTS (SELECT 1 FROM t_proj p2 WHERE p2.p_dept = d.d_id AND p2.p_prio <= 2)",
            )
          1 =>
            preds.push(
              "NOT EXISTS (SELECT 1 FROM t_proj p2 WHERE p2.p_dept = d.d_id AND p2.p_prio >= 4)",
            )
          2 =>
            preds.push(
              "d.d_id IN (SELECT p2.p_dept FROM t_proj p2 WHERE p2.p_prio >= 1)",
            )
          _ =>
            preds.push(
              "d.d_id NOT IN (SELECT e2.e_dept FROM t_emp e2 WHERE e2.e_dept IS NOT NULL AND e2.e_sal > 180)",
            )
        }
      } else if safe_e {
        preds.push("e.e_id <= 90")
        match sq {
          0 =>
            preds.push(
              "EXISTS (SELECT 1 FROM t_task k2 WHERE k2.k_emp = e.e_id AND k2.k_hours > 3)",
            )
          1 =>
            preds.push(
              "NOT EXISTS (SELECT 1 FROM t_task k2 WHERE k2.k_emp = e.e_id AND k2.k_hours > 15)",
            )
          _ =>
            preds.push(
              "e.e_dept IN (SELECT d2.d_id FROM t_dept d2 WHERE d2.d_code >= 'ENG')",
            )
        }
      } else if safe_k {
        match sq {
          0 =>
            preds.push(
              "EXISTS (SELECT 1 FROM t_proj p2 WHERE p2.p_id = k.k_proj AND p2.p_prio <= 3)",
            )
          1 =>
            preds.push(
              "NOT EXISTS (SELECT 1 FROM t_proj p2 WHERE p2.p_id = k.k_proj AND p2.p_prio >= 4)",
            )
          2 =>
            preds.push(
              "k.k_proj IN (SELECT p2.p_id FROM t_proj p2 WHERE p2.p_dept <= 15)",
            )
          _ =>
            preds.push(
              "k.k_proj NOT IN (SELECT p2.p_id FROM t_proj p2 WHERE p2.p_prio < 0)",
            )
        }
      }
    }
  }

  let qmode = rng.range(0, 12)
  if (qmode == 8 || qmode == 9) && rng.range(0, 8) == 0 {
    if safe_d {
      preds.push("d.d_id > 999")
    } else if safe_e {
      preds.push("e.e_id > 999")
    } else {
      preds.push("k.k_proj > 999")
    }
  }

  let where_sql = if preds.length() == 0 {
    ""
  } else {
    let sb = StringBuilder()
    sb.write_string(" WHERE ")
    for i in 0..<preds.length() {
      if i > 0 {
        sb.write_string(" AND ")
      }
      sb.write_string(preds[i])
    }
    sb.to_string()
  }

  let num_exprs : Array[String] = []
  let mm_cols : Array[String] = []
  let cnt_cols : Array[String] = []
  let g_cols : Array[String] = []
  if has_d {
    num_exprs.push("COALESCE(d.d_budget, 0.0)")
    num_exprs.push("CASE WHEN d.d_code = 'ENG' THEN 5.0 ELSE 1.0 END")
    mm_cols.push("d.d_code")
    mm_cols.push("d.d_budget")
    cnt_cols.push("d.d_budget")
    g_cols.push("d.d_id")
    g_cols.push("d.d_code")
  }
  if has_e {
    num_exprs.push("COALESCE(e.e_sal, 0)")
    num_exprs.push("CASE WHEN e.e_tag = 'ALPHA' THEN 10 ELSE 1 END")
    num_exprs.push("e.e_sal")
    mm_cols.push("e.e_tag")
    mm_cols.push("e.e_sal")
    cnt_cols.push("e.e_tag")
    cnt_cols.push("e.e_id")
    if shape != 7 {
      g_cols.push("e.e_dept")
      g_cols.push("e.e_tag")
    }
  }
  if has_p {
    num_exprs.push("p.p_prio")
    num_exprs.push("CASE WHEN p.p_prio = 1 THEN 4 ELSE 1 END")
    mm_cols.push("p.p_id")
    mm_cols.push("p.p_prio")
    cnt_cols.push("p.p_lead")
    g_cols.push("p.p_id")
    g_cols.push("p.p_prio")
  }
  if has_k {
    num_exprs.push("k.k_hours * 2")
    num_exprs.push("COALESCE(k.k_emp, 0)")
    mm_cols.push("k.k_hours")
    cnt_cols.push("k.k_emp")
    if shape != 5 {
      g_cols.push("k.k_proj")
      g_cols.push("k.k_emp")
    }
  }

  let num_e = num_exprs[rng.range(0, num_exprs.length())]
  let avg_e = num_exprs[rng.range(0, num_exprs.length())]
  let mm_c = mm_cols[rng.range(0, mm_cols.length())]
  let cnt_c = cnt_cols[rng.range(0, cnt_cols.length())]

  if qmode <= 3 {
    // 1-column GROUP BY (`HGOneIR`) with COUNT/SUM/AVG/MIN/MAX, HAVING, & Top-K LIMIT/OFFSET
    let gk1 = g_cols[rng.range(0, g_cols.length())]
    let hav = match rng.range(0, 6) {
      0 => " HAVING COUNT(*) >= 2"
      1 => " HAVING " + gk1 + " IS NOT NULL"
      2 => " HAVING MIN(" + mm_c + ") IS NOT NULL"
      _ => ""
    }
    let tail = match rng.range(0, 6) {
      0 => " ORDER BY gk1 ASC"
      1 => " ORDER BY gk1 ASC LIMIT 6"
      2 => " ORDER BY gk1 DESC LIMIT 5 OFFSET 2"
      3 => " ORDER BY cnt DESC, gk1 ASC LIMIT 7 OFFSET 1"
      4 => " ORDER BY gk1 ASC LIMIT 4 OFFSET 30"
      _ => ""
    }
    "SELECT " +
    gk1 +
    " AS gk1, COUNT(*) AS cnt, COUNT(" +
    cnt_c +
    ") AS cnn, SUM(" +
    num_e +
    ") AS total, AVG(" +
    avg_e +
    ") AS avg_v, MIN(" +
    mm_c +
    ") AS mn, MAX(" +
    mm_c +
    ") AS mx " +
    from_sql +
    where_sql +
    " GROUP BY " +
    gk1 +
    hav +
    tail
  } else if qmode <= 7 {
    // 2-column GROUP BY (`HGTwoIR`) with COUNT/SUM/AVG/MIN/MAX, HAVING, & Top-K LIMIT/OFFSET
    let i1 = rng.range(0, g_cols.length())
    let raw_i2 = rng.range(0, g_cols.length() - 1)
    let i2 = if raw_i2 >= i1 { raw_i2 + 1 } else { raw_i2 }
    let gk1 = g_cols[i1]
    let gk2 = g_cols[i2]
    let hav = match rng.range(0, 4) {
      0 => " HAVING COUNT(*) >= 2"
      1 => " HAVING " + gk1 + " IS NOT NULL"
      _ => ""
    }
    let tail = match rng.range(0, 5) {
      0 => " ORDER BY gk1 ASC, gk2 DESC"
      1 => " ORDER BY gk1 ASC, gk2 ASC LIMIT 8 OFFSET 2"
      2 => " ORDER BY gk1 DESC, gk2 ASC LIMIT 6"
      3 => " ORDER BY cnt DESC, gk1 ASC, gk2 ASC LIMIT 5 OFFSET 1"
      _ => ""
    }
    "SELECT " +
    gk1 +
    " AS gk1, " +
    gk2 +
    " AS gk2, COUNT(*) AS cnt, SUM(" +
    num_e +
    ") AS total, AVG(" +
    avg_e +
    ") AS avg_v, MIN(" +
    mm_c +
    ") AS mn, MAX(" +
    mm_c +
    ") AS mx " +
    from_sql +
    where_sql +
    " GROUP BY " +
    gk1 +
    ", " +
    gk2 +
    hav +
    tail
  } else if qmode <= 9 {
    // Ungrouped scalar aggregation (`HGScalarIR`, including empty-input & HAVING traps)
    let hav = match rng.range(0, 4) {
      0 => " HAVING COUNT(*) > 0"
      1 => " HAVING 1 = 0"
      _ => ""
    }
    "SELECT COUNT(*) AS cnt, COUNT(" +
    cnt_c +
    ") AS cnn, SUM(" +
    num_e +
    ") AS total, AVG(" +
    avg_e +
    ") AS avg_v, MIN(" +
    mm_c +
    ") AS mn, MAX(" +
    mm_c +
    ") AS mx " +
    from_sql +
    where_sql +
    hav
  } else if qmode == 10 {
    // Non-aggregated Top-K query with CASE WHEN, COALESCE, LIMIT & OFFSET
    let c1 = if has_d {
      "COALESCE(d.d_id, -1)"
    } else if has_p {
      "COALESCE(p.p_id, -1)"
    } else {
      "e.e_id"
    }
    let c2 = if has_e {
      "CASE WHEN e.e_sal >= 120 THEN 2 WHEN e.e_sal >= 0 THEN 1 ELSE 0 END"
    } else if has_k {
      "k.k_hours"
    } else {
      "COALESCE(p.p_prio, 0)"
    }
    let lim = 3 + rng.range(0, 7)
    let off = rng.range(0, 4)
    "SELECT " +
    c1 +
    " AS k1, " +
    c2 +
    " AS k2 " +
    from_sql +
    where_sql +
    " ORDER BY k1 ASC, k2 DESC LIMIT " +
    lim.to_string() +
    " OFFSET " +
    off.to_string()
  } else {
    // Non-aggregated SELECT / SELECT DISTINCT with deterministic ORDER BY & optional LIMIT/OFFSET
    let kw = if rng.range(0, 2) == 0 { "SELECT DISTINCT " } else { "SELECT " }
    let c1 = if has_d {
      "COALESCE(d.d_code, 'NONE')"
    } else if has_e {
      "COALESCE(e.e_tag, 'NONE')"
    } else {
      "k.k_proj"
    }
    let c2 = if has_e {
      "COALESCE(e.e_sal, -1)"
    } else if has_p {
      "COALESCE(p.p_prio, -9)"
    } else {
      "d.d_id"
    }
    let tail = if rng.range(0, 2) == 0 {
      " ORDER BY c1 ASC, c2 DESC LIMIT 12 OFFSET 2"
    } else {
      " ORDER BY c1 ASC, c2 DESC"
    }
    kw + c1 + " AS c1, " + c2 + " AS c2 " + from_sql + where_sql + tail
  }
}

///|
/// Return `true` if `sql_text` compiles to `Some(HolisticProgram)` at `O7_HolisticFusion`.
pub fn compiles_to_holistic_program(
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  sql_text : String,
) -> Bool raise @types.SqlOptError {
  let sel = @sql.parse_select_sql(sql_text)
  let bound = @plan.bind_select(catalog, sel)
  let opt7 = @optimizer.optimize_bound(bound, catalog, stats, O7_HolisticFusion)
  match opt7.physical {
    PVectorTier(prog=Some(_), ..) => true
    _ => false
  }
}

///|
/// Verify that executing `sql_text` at `level` produces the exact same result as `O0_Baseline`.
pub fn check_fuzz_query_equiv(
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  sql_text : String,
  level : @plan.OptLevel,
) -> Bool raise @types.SqlOptError {
  let sel = @sql.parse_select_sql(sql_text)
  let bound = @plan.bind_select(catalog, sel)
  let opt0 = @optimizer.optimize_bound(bound, catalog, stats, O0_Baseline)
  let optk = @optimizer.optimize_bound(bound, catalog, stats, level)
  let res0 = @exec.execute_physical(opt0.physical, opt0.out_names, catalog)
  let resk = @exec.execute_physical(optk.physical, optk.out_names, catalog)
  @types.results_equiv(res0, resk, ordered=opt0.has_order_by)
}
