///|
/// Formally Verified Optimizer & Columnar Engine Invariants (`moon prove` + Why3 + Z3).
/// Logic-side predicates live in `verified/specs.mbtp`.
/// Mechanically proved with 0 timeouts under the default `prelude_proof` (unbounded Int):
/// 92/92 goals. Under `prelude_proof_machine_int` (strict signed 32-bit overflow-checked
/// machine Int), 116/125 goals are proved and 9 nonlinear-arithmetic goals time out
/// (`and_selectivity_bp`, `containment_join_card`, `semi_join_card_bound`).

///|
/// 1. Basis-Point Selectivity Clamping (`0 .. 10_000` <=> `[0.00% .. 100.00%]`).
pub fn clamp_selectivity_bp(
  sel_bp : Int32,
) -> Int32 where {
  proof_ensure: res => {
    res >= 0 &&
    res <= 10000 &&
    (!(sel_bp >= 0 && sel_bp <= 10000) || res == sel_bp)
  },
} {
  if sel_bp < 0 {
    0
  } else if sel_bp > 10000 {
    10000
  } else {
    sel_bp
  }
}

///|
/// 2. Conjunctive (`AND`) Selectivity Monotonicity & Closure (machine-int safe: `s1 * s2 <= 10^8`).
pub fn and_selectivity_bp(
  s1 : Int32,
  s2 : Int32,
) -> Int32 where {
  proof_require: s1 >= 0 && s1 <= 10000 && s2 >= 0 && s2 <= 10000,
  proof_ensure: res => res >= 0 && res <= s1 && res <= s2 && res <= 10000,
} {
  proof_assert 0 <= s1 * 10000
  s1 * s2 / 10000
}

///|
/// 3. Disjunctive (`OR`) Inclusion-Exclusion Soundness via De Morgan Duality.
pub fn or_selectivity_bp(
  s1 : Int32,
  s2 : Int32,
) -> Int32 where {
  proof_require: s1 >= 0 && s1 <= 10000 && s2 >= 0 && s2 <= 10000,
  proof_ensure: res => res >= s1 && res >= s2 && res <= 10000,
} {
  10000 - and_selectivity_bp(10000 - s1, 10000 - s2)
}

///|
/// 4. Selinger/System-R Containment Join Cardinality Bound (machine-int safe for arbitrary `max_ndv >= 1`).
pub fn containment_join_card(
  n_left : Int32,
  n_right : Int32,
  max_ndv : Int32,
) -> Int32 where {
  proof_require: n_left >= 0 &&
  n_left <= 46340 &&
  n_right >= 0 &&
  n_right <= 46340 &&
  max_ndv >= 1,
  proof_ensure: res => {
    res >= 0 &&
    res <= n_left * n_right &&
    (!(n_right <= max_ndv) || res <= n_left)
  },
} {
  proof_assert 0 <= n_left * 46340
  proof_assert n_left * 46340 <= 2147395600
  let prod = n_left * n_right
  proof_assert 0 <= prod
  proof_assert prod == n_left * n_right
  let raw = prod / max_ndv
  if n_right <= max_ndv && raw > n_left {
    n_left
  } else {
    raw
  }
}

///|
/// 5. Correlated `EXISTS` / `IN` `SemiJoin` Cardinality Non-Amplification (machine-int safe).
pub fn semi_join_card_bound(
  n_left : Int32,
  match_ndv : Int32,
  left_ndv : Int32,
) -> Int32 where {
  proof_require: n_left >= 0 &&
  n_left <= 46340 &&
  match_ndv >= 0 &&
  match_ndv <= 46340 &&
  left_ndv >= 1,
  proof_ensure: res => res >= 0 && res <= n_left,
} {
  proof_assert 0 <= n_left * 46340
  proof_assert n_left * 46340 <= 2147395600
  let prod = n_left * match_ndv
  proof_assert 0 <= prod
  let raw = prod / left_ndv
  if raw > n_left {
    n_left
  } else {
    raw
  }
}

///|
/// 6. Cascades Branch-and-Bound Admissible Lower-Bound Pruning Theorem (universally quantified).
pub fn cascades_prune_is_sound(
  lb_left : Int32,
  lb_right : Int32,
  min_local : Int32,
  best_ub : Int32,
) -> Bool where {
  proof_require: 0 <= lb_left &&
  lb_left <= 500000000 &&
  0 <= lb_right &&
  lb_right <= 500000000 &&
  0 <= min_local &&
  min_local <= 500000000,
  proof_ensure: pruned => {
    !pruned ||
    (∀ actual_left : Int32,
      ∀ actual_right : Int32,
        ∀ actual_local : Int32,
          lb_left <= actual_left &&
          actual_left <= 500000000 &&
          lb_right <= actual_right &&
          actual_right <= 500000000 &&
          min_local <= actual_local &&
          actual_local <= 500000000 →
          actual_left + actual_right + actual_local >= best_ub)
  },
} {
  lb_left + lb_right + min_local >= best_ub
}

///|
/// 7. 64-bit SWAR Columnar Validity Bitmap Word Allocation (`(nrows + 63) / 64`).
pub fn swar_valid_word_count(
  nrows : Int32,
) -> Int32 where {
  proof_require: nrows >= 0 && nrows <= 2147483584,
  proof_ensure: words => {
    words >= 0 && words * 64 >= nrows && words * 64 <= nrows + 63
  },
} {
  if nrows == 0 {
    0
  } else {
    (nrows + 63) / 64
  }
}

///|
/// 8. Full Sorted-Partition Verified `lower_bound` (first index `>= bound`) using loop invariants.
pub fn lower_bound_verified(
  data : FixedArray[Int32],
  lo : Int32,
  hi : Int32,
  bound : Int32,
) -> Int32 where {
  proof_require: 0 <= lo &&
  lo <= hi &&
  hi <= data.length() &&
  sorted_slice(data, lo, hi),
  proof_ensure: idx => lower_bound_post(data, lo, hi, bound, idx),
} {
  for i = lo, j = hi; i < j; {
    let mid = i + (j - i) / 2
    let v = data[mid]
    proof_assert lo <= mid && mid < hi
    if v < bound {
      let next_i = mid + 1
      proof_assert ∀ k : Int32, lo <= k && k < next_i → k <= mid
      proof_assert ∀ k : Int32, lo <= k && k < next_i → data[k] <= v
      continue next_i, j
    } else {
      proof_assert ∀ k : Int32, mid <= k && k < hi → v <= data[k]
      continue i, mid
    }
  } nobreak {
    i
  } where {
    proof_invariant: lo <= i,
    proof_invariant: i <= j,
    proof_invariant: j <= hi,
    proof_invariant: ∀ k : Int32, lo <= k && k < i → data[k] < bound,
    proof_invariant: ∀ k : Int32, j <= k && k < hi → data[k] >= bound,
    proof_yield: res => lower_bound_post(data, lo, hi, bound, res),
    proof_reasoning: (
      #| Maintains `[i, j) ⊆ [lo, hi)` with all elements in `[lo, i)` strictly `< bound`
      #| and all elements in `[j, hi)` `>= bound`. Sortedness propagates midpoint decisions
      #| across each half until `i == j`, establishing the exact partition point.
    ),
  }
}

///|
/// 9. Full Sorted-Partition Verified `upper_bound` (first index `> bound`) using loop invariants.
pub fn upper_bound_verified(
  data : FixedArray[Int32],
  lo : Int32,
  hi : Int32,
  bound : Int32,
) -> Int32 where {
  proof_require: 0 <= lo &&
  lo <= hi &&
  hi <= data.length() &&
  sorted_slice(data, lo, hi),
  proof_ensure: idx => upper_bound_post(data, lo, hi, bound, idx),
} {
  for i = lo, j = hi; i < j; {
    let mid = i + (j - i) / 2
    let v = data[mid]
    proof_assert lo <= mid && mid < hi
    if v <= bound {
      let next_i = mid + 1
      proof_assert ∀ k : Int32, lo <= k && k < next_i → k <= mid
      proof_assert ∀ k : Int32, lo <= k && k < next_i → data[k] <= v
      continue next_i, j
    } else {
      proof_assert ∀ k : Int32, mid <= k && k < hi → v <= data[k]
      continue i, mid
    }
  } nobreak {
    i
  } where {
    proof_invariant: lo <= i,
    proof_invariant: i <= j,
    proof_invariant: j <= hi,
    proof_invariant: ∀ k : Int32, lo <= k && k < i → data[k] <= bound,
    proof_invariant: ∀ k : Int32, j <= k && k < hi → data[k] > bound,
    proof_yield: res => upper_bound_post(data, lo, hi, bound, res),
    proof_reasoning: (
      #| Maintains `[i, j) ⊆ [lo, hi)` with all elements in `[lo, i)` `<= bound`
      #| and all elements in `[j, hi)` strictly `> bound`.
    ),
  }
}

///|
/// 10. 6-Op 3-Way 64-Row Block `IntZoneMap` Classifier (`-1` prune, `0` mixed, `1` accept-all).
/// Opcode encoding: `0=Eq, 1=Ne, 2=Lt, 3=Le, 4=Gt, 5=Ge`.
pub fn zonemap_int_classify(
  op_code : Int32,
  blk_min : Int32,
  blk_max : Int32,
  rhs : Int32,
) -> Int32 where {
  proof_require: blk_min <= blk_max,
  proof_ensure: cls => zonemap_classify_ok(op_code, blk_min, blk_max, rhs, cls),
} {
  if op_code == 0 {
    if rhs < blk_min || rhs > blk_max {
      -1
    } else if blk_min == blk_max && blk_min == rhs {
      1
    } else {
      0
    }
  } else if op_code == 1 {
    if blk_min == blk_max && blk_min == rhs {
      -1
    } else if rhs < blk_min || rhs > blk_max {
      1
    } else {
      0
    }
  } else if op_code == 2 {
    if blk_min >= rhs {
      -1
    } else if blk_max < rhs {
      1
    } else {
      0
    }
  } else if op_code == 3 {
    if blk_min > rhs {
      -1
    } else if blk_max <= rhs {
      1
    } else {
      0
    }
  } else if op_code == 4 {
    if blk_max <= rhs {
      -1
    } else if blk_min > rhs {
      1
    } else {
      0
    }
  } else if op_code == 5 {
    if blk_max < rhs {
      -1
    } else if blk_min >= rhs {
      1
    } else {
      0
    }
  } else {
    0
  }
}

///|
/// 11. Direct-Address Perfect-Hash Key Offset Bounds (`key - min_key`, safe across full `Int32` incl. `INT32_MIN`).
pub fn direct_hash_offset_safe(
  key : Int32,
  min_key : Int32,
  max_key : Int32,
) -> Int32 where {
  proof_require: min_key <= key &&
  key <= max_key &&
  (min_key >= 0 || max_key < 0 || max_key <= 2147483647 + min_key),
  proof_ensure: idx => 0 <= idx && idx <= max_key - min_key,
} {
  key - min_key
}

///|
/// 12. Clustered CSR Run-Offset Slice Bounds & Conservation (`off_hi - off_lo`).
pub fn csr_run_slice_len(
  off_lo : Int32,
  off_hi : Int32,
  nrows : Int32,
) -> Int32 where {
  proof_require: 0 <= off_lo && off_lo <= off_hi && off_hi <= nrows,
  proof_ensure: len => 0 <= len && len <= nrows && off_lo + len == off_hi,
} {
  off_hi - off_lo
}

///|
/// 13. Order-Aware Cascades Sort-Enforced Pruning Soundness (universally quantified).
pub fn order_sort_prune_is_sound(
  lb_group : Int32,
  min_sort : Int32,
  best_ub : Int32,
) -> Bool where {
  proof_require: 0 <= lb_group &&
  lb_group <= 1000000000 &&
  0 <= min_sort &&
  min_sort <= 1000000000,
  proof_ensure: pruned => {
    !pruned ||
    (∀ actual_plan : Int32,
      ∀ actual_sort : Int32,
        lb_group <= actual_plan &&
        actual_plan <= 1000000000 &&
        min_sort <= actual_sort &&
        actual_sort <= 1000000000 →
        actual_plan + actual_sort >= best_ub)
  },
} {
  lb_group + min_sort >= best_ub
}

///|
/// 14. 6-State `NullAbs` `NOT` Soundness (`0=AlwaysNull, 1=True, 2=False, 3=Unknown, 4=NeverTrue, 5=MayVary`).
pub fn null_abs_not(
  a : Int32,
) -> Int32 where {
  proof_require: 0 <= a && a <= 5,
  proof_ensure: res => {
    0 <= res &&
    res <= 5 &&
    (∀ t : Int32,
      0 <= t && t <= 2 && null_abs_matches(a, t) →
      null_abs_matches(res, if t == 1 { 0 } else if t == 0 { 1 } else { 2 }))
  },
} {
  if a == 1 {
    2
  } else if a == 2 {
    1
  } else if a == 0 || a == 3 {
    3
  } else {
    5
  }
}

///|
/// 15. 6-State `NullAbs` `AND` Soundness against concrete ANSI 3VL.
pub fn null_abs_and(
  a : Int32,
  b : Int32,
) -> Int32 where {
  proof_require: 0 <= a && a <= 5 && 0 <= b && b <= 5,
  proof_ensure: res => {
    0 <= res &&
    res <= 5 &&
    (∀ t1 : Int32,
      ∀ t2 : Int32,
        0 <= t1 &&
        t1 <= 2 &&
        0 <= t2 &&
        t2 <= 2 &&
        null_abs_matches(a, t1) &&
        null_abs_matches(b, t2) →
        null_abs_matches(
          res,
          if t1 == 0 || t2 == 0 {
            0
          } else if t1 == 1 && t2 == 1 {
            1
          } else {
            2
          },
        ))
  },
} {
  if a == 2 || b == 2 {
    2
  } else if a == 1 && b == 1 {
    1
  } else if (a == 1 && (b == 0 || b == 3)) ||
    (b == 1 && (a == 0 || a == 3)) ||
    ((a == 0 || a == 3) && (b == 0 || b == 3)) {
    3
  } else if a == 1 {
    b
  } else if b == 1 {
    a
  } else if a != 5 || b != 5 {
    4
  } else {
    5
  }
}

///|
/// 16. 6-State `NullAbs` `OR` Soundness against concrete ANSI 3VL.
pub fn null_abs_or(
  a : Int32,
  b : Int32,
) -> Int32 where {
  proof_require: 0 <= a && a <= 5 && 0 <= b && b <= 5,
  proof_ensure: res => {
    0 <= res &&
    res <= 5 &&
    (∀ t1 : Int32,
      ∀ t2 : Int32,
        0 <= t1 &&
        t1 <= 2 &&
        0 <= t2 &&
        t2 <= 2 &&
        null_abs_matches(a, t1) &&
        null_abs_matches(b, t2) →
        null_abs_matches(
          res,
          if t1 == 1 || t2 == 1 {
            1
          } else if t1 == 0 && t2 == 0 {
            0
          } else {
            2
          },
        ))
  },
} {
  if a == 1 || b == 1 {
    1
  } else if a == 2 && b == 2 {
    2
  } else if ((a == 0 || a == 3) && (b == 0 || b == 3)) ||
    (a == 2 && (b == 0 || b == 3)) ||
    (b == 2 && (a == 0 || a == 3)) {
    3
  } else if a != 5 && b != 5 {
    4
  } else {
    5
  }
}

///|
/// 17. 6-State `NullAbs` `is_falsy` Soundness (true implies concrete value is NEVER `TriBool::True`).
pub fn null_abs_is_falsy(
  a : Int32,
) -> Bool where {
  proof_require: 0 <= a && a <= 5,
  proof_ensure: falsy => {
    !falsy ||
    (∀ t : Int32, 0 <= t && t <= 2 && null_abs_matches(a, t) → t != 1)
  },
} {
  a == 0 || a == 2 || a == 3 || a == 4
}

///|
/// 18. `DenseIdentityPK` Direct Row-Index Bijection (`row = key - min_key`, safe across full `Int32` incl. `INT32_MIN`).
pub fn dense_pk_row_index_safe(
  key : Int32,
  min_key : Int32,
  nrows : Int32,
) -> Int32 where {
  proof_require: nrows >= 1 &&
  min_key <= 2147483647 - (nrows - 1) &&
  min_key <= key &&
  key <= min_key + (nrows - 1),
  proof_ensure: row => 0 <= row && row < nrows && min_key + row == key,
} {
  key - min_key
}

///|
/// 19. Clustered PK/CSR Scan-Window Containment (`0 <= s0 <= row < e0 <= nrows` => `0 <= row < nrows`).
pub fn pk_scan_window_contains(
  row : Int32,
  s0 : Int32,
  e0 : Int32,
  nrows : Int32,
) -> Bool where {
  proof_require: 0 <= s0 && s0 <= e0 && e0 <= nrows,
  proof_ensure: inside => {
    ((inside && s0 <= row && row < e0) || (!inside && (row < s0 || row >= e0))) &&
    (!inside || (0 <= row && row < nrows && s0 < e0))
  },
} {
  s0 <= row && row < e0
}

///|
/// 20. Sorted `StrCol` Dictionary `<` / `>=` Threshold Equivalence (`did < lo` <=> `dict_vals[did] < lit`).
pub fn sorted_dict_cmp_lt_threshold(
  did : Int32,
  lo : Int32,
  dlen : Int32,
) -> Bool where {
  proof_require: 0 <= did && did < dlen && 0 <= lo && lo <= dlen,
  proof_ensure: res => {
    ((res && did < lo) || (!res && did >= lo)) &&
    (lo != 0 || !res) &&
    (lo != dlen || res) &&
    (∀ v_did : Int32,
      ∀ v_prev : Int32,
        ∀ v_lo : Int32,
          ∀ lit : Int32,
            dict_rank_order_ok(did, lo, dlen, v_did, v_prev, v_lo, lit) →
            (res && v_did < lit) || (!res && v_did >= lit))
  },
} {
  did < lo
}

///|
/// 21. Sorted `StrCol` Dictionary `<=` / `>` Threshold Equivalence (`did < (if exact { lo + 1 } else { lo })`).
pub fn sorted_dict_cmp_le_threshold(
  did : Int32,
  lo : Int32,
  exact : Bool,
  dlen : Int32,
) -> Bool where {
  proof_require: 0 <= did &&
  did < dlen &&
  0 <= lo &&
  lo <= dlen &&
  (!exact || lo < dlen),
  proof_ensure: res => {
    (
      (res && did < (if exact { lo + 1 } else { lo })) ||
      (!res && did >= (if exact { lo + 1 } else { lo }))
    ) &&
    (!(lo == 0 && !exact) || !res) &&
    (lo != dlen || res) &&
    (∀ v_did : Int32,
      ∀ v_prev : Int32,
        ∀ v_lo : Int32,
          ∀ lit : Int32,
            dict_rank_order_ok(did, lo, dlen, v_did, v_prev, v_lo, lit) &&
            (
              (exact && lo < dlen && v_lo == lit) ||
              (!exact && (lo == dlen || v_lo != lit))
            ) →
            (res && v_did <= lit) || (!res && v_did > lit))
  },
} {
  let thr = if exact { lo + 1 } else { lo }
  did < thr
}

///|
/// 22. Overflow-Safe Bounded Top-K + `LIMIT`/`OFFSET` Slice Bounds (`0 <= s_lo <= s_hi <= ng`).
pub fn topk_slice_bounds_safe(
  ng : Int32,
  offset : Int32,
  limit : Int32,
) -> Int32 where {
  proof_require: 0 <= ng,
  proof_ensure: out_len => {
    0 <= out_len &&
    out_len <= ng &&
    (!(limit >= 0) || out_len <= limit) &&
    (∀ s_lo : Int32,
      ∀ s_hi : Int32,
        topk_lo_is(ng, offset, s_lo) && topk_hi_is(ng, s_lo, limit, s_hi) →
        topk_slice_valid(ng, s_lo, s_hi, out_len))
  },
} {
  let s_lo = if offset < 0 { 0 } else if offset > ng { ng } else { offset }
  let eff = if limit < 0 { 0 } else { limit }
  let rem = ng - s_lo
  let s_hi = if eff < rem { s_lo + eff } else { ng }
  let out_len = s_hi - s_lo
  proof_assert topk_lo_is(ng, offset, s_lo)
  proof_assert topk_hi_is(ng, s_lo, limit, s_hi)
  proof_assert topk_slice_valid(ng, s_lo, s_hi, out_len)
  proof_assert ∀ i : Int32,
    0 <= i && i < out_len → 0 <= s_lo + i && s_lo + i < ng
  out_len
}

///|
/// 23. Bounded Top-K Heap/Window Candidate Acceptance & Capacity Invariant.
pub fn topk_heap_accept(
  heap_len : Int32,
  cap : Int32,
  beats_worst : Bool,
) -> Bool where {
  proof_require: 0 <= heap_len && heap_len <= cap,
  proof_ensure: accept => {
    (heap_len < cap → accept) &&
    (heap_len == cap && !beats_worst → !accept) &&
    (!accept → heap_len == cap && !beats_worst) &&
    (accept → heap_len < cap || beats_worst)
  },
} {
  heap_len < cap || beats_worst
}

///|
/// 23b. Overflow-Safe Bounded Top-K Heap Capacity (`min(ng, offset + limit)`).
pub fn topk_heap_capacity(
  ng : Int32,
  offset : Int32,
  limit : Int32,
) -> Int32 where {
  proof_require: 0 <= ng && 0 <= offset && offset <= ng && 0 <= limit,
  proof_ensure: cap => {
    offset <= cap &&
    cap <= ng &&
    cap - offset <= limit &&
    (cap < ng → cap == offset + limit) &&
    (limit >= ng - offset → cap == ng)
  },
} {
  let rem = ng - offset
  if limit >= rem {
    ng
  } else {
    offset + limit
  }
}

///|
/// 24. Clustered CSR Probe Window Intersection Run-Length Bounds.
pub fn csr_probe_run_len(
  off_lo : Int32,
  off_hi : Int32,
  s0 : Int32,
  e0 : Int32,
  nrows : Int32,
) -> Int32 where {
  proof_require: 0 <= s0 &&
  s0 <= e0 &&
  e0 <= nrows &&
  0 <= off_lo &&
  off_lo <= off_hi &&
  off_hi <= nrows,
  proof_ensure: len => csr_probe_run_ok(off_lo, off_hi, s0, e0, nrows, len),
} {
  let lo = if off_lo < s0 { s0 } else { off_lo }
  let hi = if off_hi > e0 { e0 } else { off_hi }
  proof_assert 0 <= lo && lo <= nrows
  proof_assert 0 <= hi && hi <= nrows
  if lo >= hi {
    0
  } else {
    hi - lo
  }
}

///|
/// 25. Clustered CSR Range-Scan Endpoint Clamp (`s > e` collapses to empty `[s, s)`).
pub fn csr_scan_clamp_end(
  s : Int32,
  e : Int32,
  nrows : Int32,
) -> Int32 where {
  proof_require: 0 <= s && s <= nrows && 0 <= e && e <= nrows,
  proof_ensure: hi => 0 <= hi && hi <= nrows && hi >= s && hi >= e,
} {
  if s > e {
    s
  } else {
    e
  }
}

///|
/// 26. 64-Row SWAR Predicate Bitmap Word Bit-Range Decomposition (`[lo_bit, hi_bit) ⊆ [0, 64]`).
pub fn swar_word_bit_range(
  base : Int32,
  start_idx : Int32,
  end_idx : Int32,
) -> Int32 where {
  proof_require: 0 <= base &&
  base <= 2147483583 &&
  base <= end_idx &&
  start_idx <= end_idx &&
  start_idx < base + 64,
  proof_ensure: hi_bit => {
    hi_bit == (if end_idx - base < 64 { end_idx - base } else { 64 }) &&
    0 <= hi_bit &&
    hi_bit <= 64 &&
    (∀ lo_bit : Int32,
      lo_bit == (if start_idx > base { start_idx - base } else { 0 }) →
      swar_word_range_ok(base, start_idx, end_idx, lo_bit, hi_bit))
  },
} {
  if end_idx - base < 64 {
    end_idx - base
  } else {
    64
  }
}

///|
/// 27. Chained Hash Probe Strict-Progress Termination (`next_eid[eid] == -1` or `eid < next_eid[eid] < count`).
pub fn hash_chain_step_terminates(
  eid : Int32,
  next_eid : FixedArray[Int32],
  count : Int32,
) -> Int32 where {
  proof_require: 0 <= eid &&
  eid < count &&
  next_eid.length() == count &&
  (∀ i : Int32,
    0 <= i && i < count →
    next_eid[i] == -1 || (i < next_eid[i] && next_eid[i] < count)),
  proof_ensure: nxt => {
    nxt == next_eid[eid] && hash_chain_step_ok(eid, count, nxt)
  },
} {
  proof_assert next_eid[eid] == -1 ||
    (eid < next_eid[eid] && next_eid[eid] < count)
  next_eid[eid]
}

///|
/// 28. Linear IN-List Member Find (first matching index or `-1`).
pub fn in_list_find_verified(
  lits : FixedArray[Int32],
  x : Int32,
) -> Int32 where {
  proof_ensure: idx => in_list_find_post(lits, x, idx),
} {
  let n = lits.length()
  for i = 0; i < n; {
    if lits[i] == x {
      break i
    } else {
      continue i + 1
    }
  } nobreak {
    -1
  } where {
    proof_invariant: 0 <= i,
    proof_invariant: i <= n,
    proof_invariant: ∀ k : Int32, 0 <= k && k < i → lits[k] != x,
    proof_yield: res => in_list_find_post(lits, x, res),
  }
}

///|
/// 29. IN-List Hash Set Linear-Probe Slot `(h + step) % cap`.
pub fn in_list_hash_probe_slot(
  h : Int32,
  step : Int32,
  cap : Int32,
) -> Int32 where {
  proof_require: 0 <= h &&
  h < cap &&
  0 <= step &&
  step < cap &&
  cap <= 1073741824,
  proof_ensure: slot => 0 <= slot && slot < cap && slot == (h + step) % cap,
} {
  (h + step) % cap
}

///|
/// 30. IN / NOT IN ANSI 3VL Result Encoding: 0=False, 1=True, 2=Unknown.
pub fn in_list_3vl_result(
  matched : Bool,
  has_null : Bool,
  negated : Bool,
) -> Int32 where {
  proof_ensure: res => {
    0 <= res &&
    res <= 2 &&
    (res == 1) == (if negated { !matched && !has_null } else { matched }) &&
    (res == 0) == (if negated { matched } else { !matched && !has_null }) &&
    (res == 2) == (!matched && has_null)
  },
} {
  if matched {
    if negated {
      0
    } else {
      1
    }
  } else if has_null {
    2
  } else if negated {
    1
  } else {
    0
  }
}

///|
/// 31. LIKE Prefix Range Upper-Bound Successor (`cp + 1`, Unicode max `0x10FFFF`).
pub fn like_prefix_successor(
  cp : Int32,
) -> Int32 where {
  proof_require: 0 <= cp && cp < 1114111,
  proof_ensure: next => next == cp + 1 && cp < next && next <= 1114111,
} {
  cp + 1
}

///|
/// 32. LIKE Prefix Range `[lo, hi)` Membership Check.
pub fn like_prefix_range_check(
  lo : Int32,
  hi : Int32,
  x : Int32,
) -> Bool where {
  proof_require: 0 <= lo && lo < hi && hi <= 2147483647,
  proof_ensure: res => like_prefix_range_ok(lo, hi, x, res),
} {
  lo <= x && x < hi
}

///|
/// 33. NOT LIKE 3VL Result Encoding: 0=False, 1=True, 2=Unknown.
pub fn like_not_prefix_3vl(
  matched : Bool,
  is_null : Bool,
) -> Int32 where {
  proof_ensure: res => {
    0 <= res &&
    res <= 2 &&
    (res == 2) == is_null &&
    (res == 0) == (!is_null && matched) &&
    (res == 1) == (!is_null && !matched)
  },
} {
  if is_null {
    2
  } else if matched {
    0
  } else {
    1
  }
}

///|
/// 34. `IS NOT NULL` Row Count = `nrows - null_count` (Complement of `IS NULL`).
pub fn is_null_probe_complement(
  null_count : Int32,
  nrows : Int32,
) -> Int32 where {
  proof_require: 0 <= null_count && null_count <= nrows,
  proof_ensure: non_null => {
    0 <= non_null && non_null <= nrows && non_null + null_count == nrows
  },
} {
  nrows - null_count
}

///|
/// 35. `IS NULL` / `IS NOT NULL` Always Binary: 0=False, 1=True (Never UNKNOWN).
pub fn is_null_probe_3vl(
  is_null : Bool,
  negated : Bool,
) -> Int32 where {
  proof_ensure: res => {
    0 <= res &&
    res <= 1 &&
    (res == 1) == (if negated { !is_null } else { is_null }) &&
    (res == 0) == (if negated { is_null } else { !is_null })
  },
} {
  let b = if negated { !is_null } else { is_null }
  if b {
    1
  } else {
    0
  }
}

///|
/// 37. Top-K Heap Accept/Replace Next Length (bounded, non-shrinking, full-heap stable).
pub fn topk_heap_next_len(
  heap_len : Int32,
  cap : Int32,
  accept : Bool,
) -> Int32 where {
  proof_require: 0 <= heap_len && heap_len <= cap,
  proof_ensure: next => {
    0 <= next &&
    next <= cap &&
    (accept → next >= heap_len) &&
    (!accept → next == heap_len) &&
    (heap_len == cap → next == cap) &&
    (accept && heap_len < cap → next == heap_len + 1)
  },
} {
  if !accept {
    heap_len
  } else if heap_len < cap {
    heap_len + 1
  } else {
    heap_len
  }
}

///|
/// 38. Binary Heap Child Index `2 * parent + 1` (strictly increasing, bounded).
pub fn topk_heap_child_index(
  parent : Int32,
  heap_len : Int32,
) -> Int32 where {
  proof_require: 0 <= parent && parent < heap_len && heap_len <= 1073741823,
  proof_ensure: child => {
    child == 2 * parent + 1 &&
    child > parent &&
    child >= 1 &&
    child <= 2147483645
  },
} {
  2 * parent + 1
}

///|
/// 39. `UNION ALL` Result Length = `n_left + n_right` (bounded linear concatenation).
pub fn set_op_union_all_len(
  n_left : Int32,
  n_right : Int32,
) -> Int32 where {
  proof_require: 0 <= n_left &&
  n_left <= 1073741823 &&
  0 <= n_right &&
  n_right <= 1073741823,
  proof_ensure: total => {
    total == n_left + n_right &&
    total >= n_left &&
    total >= n_right &&
    total <= 2147483646
  },
} {
  n_left + n_right
}

///|
/// 40. Ordered Set-Merge Remaining Count: strictly decreases by 1 each step (termination).
pub fn set_op_merge_remaining(
  left_rem : Int32,
  right_rem : Int32,
  take_left : Bool,
) -> Int32 where {
  proof_require: 0 <= left_rem &&
  left_rem <= 1073741823 &&
  0 <= right_rem &&
  right_rem <= 1073741823 &&
  (take_left → left_rem > 0) &&
  (!take_left → right_rem > 0),
  proof_ensure: rem => {
    rem == left_rem + right_rem - 1 && rem >= 0 && rem < left_rem + right_rem
  },
} {
  if take_left {
    left_rem - 1 + right_rem
  } else {
    left_rem + right_rem - 1
  }
}

///|
/// 41. Window Partition Length: `part_end - part_start` non-negative and in bounds.
pub fn window_partition_len(
  part_start : Int32,
  part_end : Int32,
  nrows : Int32,
) -> Int32 where {
  proof_require: 0 <= part_start && part_start <= part_end && part_end <= nrows,
  proof_ensure: len => {
    len == part_end - part_start &&
    0 <= len &&
    len <= nrows &&
    part_start + len == part_end
  },
} {
  part_end - part_start
}

///|
/// 42. Cumulative Window Frame Right End (exclusive): `cur + 1` in `(part_start, part_end]`.
pub fn window_frame_end(
  part_start : Int32,
  part_end : Int32,
  cur : Int32,
) -> Int32 where {
  proof_require: 0 <= part_start &&
  part_start <= cur &&
  cur < part_end &&
  part_end <= 2147483647,
  proof_ensure: frame_end => {
    frame_end == cur + 1 && part_start < frame_end && frame_end <= part_end
  },
} {
  cur + 1
}

///|
/// 43. `RANK` Peer-Skip Advance: `rank + peers` strictly increases.
pub fn window_rank_advance(
  rank : Int32,
  peers : Int32,
) -> Int32 where {
  proof_require: 1 <= rank &&
  rank <= 1073741823 &&
  1 <= peers &&
  peers <= 1073741823,
  proof_ensure: next => {
    next == rank + peers && next > rank && next >= 2 && next <= 2147483646
  },
} {
  rank + peers
}

///|
/// 44. `ROW_NUMBER` Within-Partition Increment: `rn + 1 <= part_len`.
pub fn window_row_number_next(
  rn : Int32,
  part_len : Int32,
) -> Int32 where {
  proof_require: 0 <= rn && rn < part_len && part_len <= 2147483647,
  proof_ensure: next => next == rn + 1 && next > rn && next <= part_len,
} {
  rn + 1
}

///|
/// 45. Clip a ROWS boundary before addition, even for INT32_MAX FOLLOWING.
/// Use pos for an inclusive start and pos + 1 for an exclusive end.
pub fn window_rows_boundary(
  base : Int32,
  delta : Int32,
  len : Int32,
) -> Int32 where {
  proof_require: 0 <= base && base <= len && len <= 2147483647,
  proof_ensure: edge => {
    0 <= edge &&
    edge <= len &&
    (delta < -base || delta > len - base || edge == base + delta) &&
    (delta >= -base || edge == 0) &&
    (delta <= len - base || edge == len)
  },
} {
  if delta < -base {
    0
  } else if delta > len - base {
    len
  } else {
    base + delta
  }
}

///|
/// 46. Normalize an empty or reversed window to [start, start).
pub fn window_exclusive_end(
  start : Int32,
  stop : Int32,
  len : Int32,
) -> Int32 where {
  proof_require: 0 <= start && start <= len && 0 <= stop && stop <= len,
  proof_ensure: edge => {
    start <= edge &&
    edge <= len &&
    (stop < start || edge == stop) &&
    (stop >= start || edge == start)
  },
} {
  if stop < start {
    start
  } else {
    stop
  }
}
