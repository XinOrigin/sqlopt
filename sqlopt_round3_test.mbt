///|
/// Round 3 (`O3_DPhypCBO`) Deep Audit:
/// - Exhaustive All-Bushy-Subsets Optimality Proof for `DPhyp` (Chain, Star, Cycle, Hyperedge)
/// - MCV + Equi-Depth Histogram Q-Error Audit (`RARE_BOX` vs `SM_CASE` + `BETWEEN` intervals)
/// - Bushy Join Tree Synthesis & SemiJoin Pushdown Verification
/// - 150-Query QuickCheck Differential Fuzzing (`O3_DPhypCBO === O0_Baseline`)

///|
/// Brute-force Catalan/subset DP over `2^k` subsets (no `DPhyp` exclusion pruning)
/// used as an exact optimality oracle for `solve_dphyp_join_cluster`.
fn exhaustive_bushy_oracle_cost(
  vertices_phys : Array[(@plan.PhysicalPlan, Array[@plan.ColMeta])],
  raw_conjuncts : Array[@plan.BExpr],
  stats : @stats.StatsCatalog,
) -> (Double, Int32) raise @types.SqlOptError {
  let k = vertices_phys.length()
  let full = (1 << k) - 1
  let col_to_v : Map[@plan.ColId, Int32] = Map([])
  let schema_map : Map[@plan.ColId, @plan.ColMeta] = Map([])
  for i in 0..<k {
    for c in vertices_phys[i].1 {
      col_to_v[c.col_id] = i
      schema_map[c.col_id] = c
    }
  }
  let closed = @optimizer.infer_transitive_predicates(raw_conjuncts)
  let pred_masks : Array[(@plan.RelSet, @plan.BExpr)] = []
  for p in closed {
    let cols : Map[@plan.ColId, Bool] = Map([])
    @plan.collect_col_ids(p, cols)
    let mut rm = @plan.RelSet::empty()
    for cid, _ in cols {
      match col_to_v.get(cid) {
        Some(vi) => rm = rm.union(@plan.RelSet::singleton(vi))
        None => ()
      }
    }
    if rm.count() >= 2 {
      pred_masks.push((rm, p))
    }
  }
  let dummy_sub = fn(
    _p : @plan.LogicalPlan,
  ) -> @plan.PhysicalPlan raise @types.SqlOptError {
    raise @types.PlanError("No subqueries in oracle")
  }
  let dp : Map[Int32, (@plan.PhysicalPlan, Array[@plan.ColMeta])] = Map([])
  for i in 0..<k {
    dp[1 << i] = vertices_phys[i]
  }
  let mut brute_pairs = 0
  for mask in 1..<=full {
    // Enumerate unordered proper partitions `s1 < s2` with `s1 | s2 == mask`
    let mut s1 = (mask - 1) & mask
    while s1 > 0 {
      let s2 = mask ^ s1
      if s1 < s2 {
        match (dp.get(s1), dp.get(s2)) {
          (Some((p1, sch1)), Some((p2, sch2))) => {
            let rs1 : @plan.RelSet = {
              bits: s1.reinterpret_as_uint().to_uint64(),
            }
            let rs2 : @plan.RelSet = {
              bits: s2.reinterpret_as_uint().to_uint64(),
            }
            let rsu = rs1.union(rs2)
            let app : Array[@plan.BExpr] = []
            for pm in pred_masks {
              if pm.0.is_subset_of(rsu) &&
                !pm.0.is_subset_of(rs1) &&
                !pm.0.is_subset_of(rs2) {
                app.push(pm.1)
              }
            }
            if !app.is_empty() {
              brute_pairs += 1
              let jcond = Some(@plan.combine_conjuncts(app))
              let (lp, lsch, rp, rsch) = if p1.cost().est_rows <=
                p2.cost().est_rows {
                (p1, sch1, p2, sch2)
              } else {
                (p2, sch2, p1, sch1)
              }
              let (lk, rk, rb) = @optimizer.extract_equi_join_keys(
                jcond, lsch, rsch,
              )
              let est = @stats.estimate_join_cardinality(
                lp.cost().est_rows,
                rp.cost().est_rows,
                lk,
                rk,
                rb,
                Inner,
                stats,
                schema_map,
              )
              let cand = @optimizer.build_hash_or_nl_join(
                lp,
                rp,
                lsch,
                rsch,
                Inner,
                jcond,
                Some(est),
                dummy_sub,
                allow_cbo=true,
              )
              let upd = match dp.get(mask) {
                Some((ex, _)) => cand.cost().total_cost < ex.cost().total_cost
                None => true
              }
              if upd {
                let comb : Array[@plan.ColMeta] = []
                for c in lsch {
                  comb.push(c)
                }
                for c in rsch {
                  comb.push(c)
                }
                dp[mask] = (cand, comb)
              }
            }
          }
          _ => ()
        }
      }
      s1 = (s1 - 1) & mask
    }
  }
  match dp.get(full) {
    Some((win, _)) => (win.cost().total_cost, brute_pairs)
    None => raise @types.PlanError("Disconnected graph inconnected oracle")
  }
}

///|
fn has_bushy_join(plan : @plan.PhysicalPlan) -> Bool {
  match plan {
    PHashJoin(left~, right~, ..)
    | PMergeJoin(left~, right~, ..)
    | PNestedLoopJoin(left~, right~, ..) => {
      let l_is_join = left
        is (PHashJoin(..) | PMergeJoin(..) | PNestedLoopJoin(..))
      let r_is_join = right
        is (PHashJoin(..) | PMergeJoin(..) | PNestedLoopJoin(..))
      if l_is_join && r_is_join {
        true
      } else {
        has_bushy_join(left) || has_bushy_join(right)
      }
    }
    PFilter(input~, ..)
    | PProject(input~, ..)
    | PHashAggregate(input~, ..)
    | PStreamAggregate(input~, ..)
    | PSort(input~, ..)
    | PDistinct(input~, ..)
    | PLimit(input~, ..) => has_bushy_join(input)
    _ => false
  }
}

///|
test "O3_DPhypCBO optimality proof against exhaustive Catalan oracle on Chain, Star, Cycle & Hyperedge" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let topologies = [
    // 1. 5-table Snowflake Chain (`Q02`)
    @bench_suite.canonical_queries()[1].sql,
    // 2. 6-table Star/Snowflake (`Q08` — triggers genuine bushy join tree!)
    @bench_suite.canonical_queries()[7].sql,
    // 3. 4-table Cycle graph (`lineitem - orders - customer - supplier - lineitem` on nationkey!)
    "SELECT COUNT(*) FROM lineitem l JOIN orders o ON l.l_orderkey = o.o_orderkey JOIN customer c ON o.o_custkey = c.c_custkey JOIN supplier s ON l.l_suppkey = s.s_suppkey AND c.c_nationkey = s.s_nationkey WHERE c.c_mktsegment = 'BUILDING'",
    // 4. 4-table True 3-Relation Hyperedge (`l.l_partkey + o.o_custkey = s.s_suppkey` + `s.s_nationkey = n.n_nationkey`)
    "SELECT COUNT(*) FROM lineitem l JOIN orders o ON l.l_orderkey = o.o_orderkey JOIN supplier s ON l.l_partkey + o.o_custkey = s.s_suppkey JOIN nation n ON s.s_nationkey = n.n_nationkey WHERE n.n_regionkey = 1",
  ]
  let dummy_sub = fn(
    _p : @plan.LogicalPlan,
  ) -> @plan.PhysicalPlan raise @types.SqlOptError {
    raise @types.PlanError("No subqueries")
  }
  for q_sql in topologies {
    let sel = @sql.parse_select_sql(q_sql)
    let bound = @plan.bind_select(cat, sel)
    let rw = @optimizer.pushdown_semi_anti_joins(
      @optimizer.rewrite_logical(bound.logical),
    )
    // Locate inner join root inside `rw`
    let mut cur = rw
    while !(cur is LJoin(kind=Inner | Cross, ..)) {
      match cur {
        LProject(input~, ..)
        | LSort(input~, ..)
        | LAggregate(input~, ..)
        | LFilter(input~, ..)
        | LDistinct(input~, ..)
        | LLimit(input~, ..) => cur = input
        _ => break
      }
    }
    let vertices : Array[(@plan.PhysicalPlan, Array[@plan.ColMeta])] = []
    let raw_conj : Array[@plan.BExpr] = []
    let stack : Array[@plan.LogicalPlan] = [cur]
    while !stack.is_empty() {
      let p = match stack.pop() {
        Some(node) => node
        None => break
      }
      match p {
        LJoin(left~, right~, kind=Inner | Cross, cond~, ..) => {
          stack.push(right)
          stack.push(left)
          match cond {
            Some(c) => @plan.split_conjuncts(c, raw_conj)
            None => ()
          }
        }
        _ => {
          let (vp, vsch, _) = @optimizer.lower_dphyp_cbo(p, cat, stats)
          vertices.push((vp, vsch))
        }
      }
    }
    let (dphyp_plan, _, dphyp_pairs) = @optimizer.solve_dphyp_join_cluster(
      vertices, raw_conj, stats, dummy_sub,
    )
    let (oracle_cost, _) = exhaustive_bushy_oracle_cost(
      vertices, raw_conj, stats,
    )
    assert_true((dphyp_plan.cost().total_cost - oracle_cost).abs() <= 1.0e-6)
    assert_true(dphyp_pairs > 0)
  }

  // Verify Q08 synthesizes a genuine BUSHY join tree `(part ⋈ lineitem) ⋈ ((region ⋈ nation) ⋈ supplier)`!
  let q8_bound = @plan.bind_select(
    cat,
    @sql.parse_select_sql(@bench_suite.canonical_queries()[7].sql),
  )
  let q8_opt = @optimizer.optimize_bound(q8_bound, cat, stats, O3_DPhypCBO)
  assert_true(has_bushy_join(q8_opt.physical))
}

///|
test "O3_DPhypCBO MCV skew accuracy (Q-Error = 1.0 on RARE_BOX vs SM_CASE) and SemiJoin pushdown" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=2)
  // 1. Exact MCV cardinality on skewed `part.p_container` (`RARE_BOX` = 2 rows vs `SM_CASE` = 79 rows)
  let b_rare = @plan.bind_select(
    cat,
    @sql.parse_select_sql(
      "SELECT p_partkey FROM part WHERE p_container = 'RARE_BOX'",
    ),
  )
  let opt_rare = @optimizer.optimize_bound(b_rare, cat, stats, O3_DPhypCBO)
  let b_hot = @plan.bind_select(
    cat,
    @sql.parse_select_sql(
      "SELECT p_partkey FROM part WHERE p_container = 'SM_CASE'",
    ),
  )
  let opt_hot = @optimizer.optimize_bound(b_hot, cat, stats, O3_DPhypCBO)
  let db0 = @sqlopt.Database::{
    catalog: cat,
    stats,
    default_level: O0_Baseline,
  }
  let db3 = @sqlopt.Database::{
    catalog: cat,
    stats,
    default_level: O3_DPhypCBO,
  }
  let actual_rare = db0.query(
    "SELECT p_partkey FROM part WHERE p_container = 'RARE_BOX'",
  ).rows.length()
  let actual_hot = db0.query(
    "SELECT p_partkey FROM part WHERE p_container = 'SM_CASE'",
  ).rows.length()
  assert_eq(actual_rare, 2)
  assert_eq(actual_hot, 78)
  assert_true(
    (opt_rare.physical.cost().est_rows - actual_rare.to_double()).abs() < 0.01,
  )
  assert_true(
    (opt_hot.physical.cost().est_rows - actual_hot.to_double()).abs() < 0.01,
  )

  // 2. SemiJoin pushdown into Inner join + disconnected Cross join safety
  let q_semi_push =
    #|SELECT COUNT(*) FROM lineitem l
    #|JOIN orders o ON l.l_orderkey = o.o_orderkey
    #|WHERE EXISTS (SELECT 1 FROM customer c WHERE c.c_custkey = o.o_custkey AND c.c_custkey <= 5)
  assert_true(
    @types.results_equiv(
      db0.query(q_semi_push),
      db3.query(q_semi_push),
      ordered=false,
    ),
  )
  let q_cross = "SELECT COUNT(*) FROM region r CROSS JOIN nation n WHERE r.r_regionkey = 1 AND n.n_nationkey < 3"
  assert_true(
    @types.results_equiv(db0.query(q_cross), db3.query(q_cross), ordered=false),
  )
}

///|
test "O3_DPhypCBO 12-query TPC-H suite exact equivalence + >=30% work reduction over O2_Physical" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=2)
  let (_, ref_res) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O0_Baseline,
    repeats=1,
  )
  let (s2, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O2_Physical,
    repeats=1,
    reference=Some(ref_res),
  )
  let (s3, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O3_DPhypCBO,
    repeats=1,
    reference=Some(ref_res),
  )
  // Mandate: O3_DPhypCBO must reduce total work by >= 30% over O2_Physical!
  assert_true(s3.total_work.to_int64() * 10L <= s2.total_work.to_int64() * 7L)
}

///|
test "QuickCheck 150 randomized SQL queries: O3_DPhypCBO === O0_Baseline" {
  let (cat, stats) = @bench_suite.build_adversarial_fuzz_catalog()
  @quickcheck.check(
    (seed : UInt64) => {
      let q = @bench_suite.gen_fuzz_sql(seed)
      @bench_suite.check_fuzz_query_equiv(cat, stats, q, O3_DPhypCBO)
    },
    count=150U,
    seed=20261221UL,
    counterexample_context=(seed : UInt64) => @bench_suite.gen_fuzz_sql(seed),
  )
}
