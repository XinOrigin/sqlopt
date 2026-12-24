///|
/// Round 10 (`R10-4`): Bounded Top-K Heap for `ORDER BY ... LIMIT`.
/// - Overflow-safe capacity `min(ng, offset + limit)` via `@verified.topk_heap_capacity`.
/// - Bounded max-heap selection with strict total-order `better` (callers include
///   stable input-index tie-breakers).
/// - Stable full-sort helpers used by latemat `PSort` / `PLimit(PSort)` and holistic
///   `HSSingleSlot` / `HSTwoSlots` / `HSGeneral` so `ordered=true` equivalence holds.

///|
/// Overflow-safe Top-K heap capacity: clamps `offset`/`limit` and delegates to
/// `@verified.topk_heap_capacity(ng, offset, limit)`.
pub fn topk_capacity_safe(ng : Int32, offset : Int32, limit : Int32) -> Int32 {
  if ng <= 0 {
    return 0
  }
  let eff_off = if offset < 0 { 0 } else if offset > ng { ng } else { offset }
  let eff_lim = if limit < 0 { 0 } else { limit }
  @verified.topk_heap_capacity(ng, eff_off, eff_lim)
}

///|
/// Bounded Top-K selection: returns the `min(k, n)` indices from `0..<n` that are
/// best according to `better`, ordered from best to worst.
/// `better(i, j)` must be a strict total order (`true` iff `i` precedes `j`).
pub fn topk_heap_select(
  n : Int32,
  k : Int32,
  better : (Int32, Int32) -> Bool,
) -> Array[Int32] {
  if n <= 0 || k <= 0 {
    return []
  }
  let cap = if k < n { k } else { n }
  let heap : Array[Int32] = Array::make(cap, 0)
  let mut heap_len = 0
  for i in 0..<n {
    let accept = heap_len < cap ||
      @verified.topk_heap_accept(heap_len, cap, better(i, heap[0]))
    if accept {
      if heap_len < cap {
        let mut pos = heap_len
        heap[pos] = i
        while pos > 0 {
          let parent = (pos - 1) / 2
          if better(heap[parent], heap[pos]) {
            let tmp = heap[parent]
            heap[parent] = heap[pos]
            heap[pos] = tmp
            pos = parent
          } else {
            break
          }
        }
      } else {
        heap[0] = i
        let mut pos = 0
        while true {
          let left = @verified.topk_heap_child_index(pos, cap)
          if left >= cap {
            break
          }
          let right = left + 1
          let mut worst = left
          if right < cap && better(heap[left], heap[right]) {
            worst = right
          }
          if better(heap[pos], heap[worst]) {
            let tmp = heap[pos]
            heap[pos] = heap[worst]
            heap[worst] = tmp
            pos = worst
          } else {
            break
          }
        }
      }
    }
    heap_len = @verified.topk_heap_next_len(heap_len, cap, accept)
  }
  let out : Array[Int32] = Array::make(heap_len, 0)
  let mut len = heap_len
  while len > 0 {
    out[len - 1] = heap[0]
    len -= 1
    if len > 0 {
      heap[0] = heap[len]
      let mut pos = 0
      while true {
        let left = @verified.topk_heap_child_index(pos, len)
        if left >= len {
          break
        }
        let right = left + 1
        let mut worst = left
        if right < len && better(heap[left], heap[right]) {
          worst = right
        }
        if better(heap[pos], heap[worst]) {
          let tmp = heap[pos]
          heap[pos] = heap[worst]
          heap[worst] = tmp
          pos = worst
        } else {
          break
        }
      }
    }
  }
  out
}

///|
fn topk_sel_phys(sel : FixedArray[Int32]?, logical_idx : Int32) -> Int32 {
  match sel {
    Some(s) => s[logical_idx]
    None => logical_idx
  }
}

///|
/// Stable full sort of `0..<n` logical rows by `cmp_phys(phys_a, phys_b)`,
/// breaking ties by input index ascending. Returns physical indices in sorted order.
pub fn topk_sort_sel_phys(
  sel : FixedArray[Int32]?,
  n : Int32,
  cmp_phys : (Int32, Int32) -> Int32,
) -> FixedArray[Int32] {
  if n <= 0 {
    return FixedArray::make(0, 0)
  }
  let ord : Array[Int32] = Array::make(n, 0)
  for i in 0..<n {
    ord[i] = i
  }
  if n <= 32 {
    for i in 1..<n {
      let cur = ord[i]
      let pc = topk_sel_phys(sel, cur)
      let mut j = i - 1
      while j >= 0 {
        let pj = topk_sel_phys(sel, ord[j])
        let c = cmp_phys(pj, pc)
        let before = if c < 0 {
          true
        } else if c > 0 {
          false
        } else {
          ord[j] < cur
        }
        if before {
          break
        }
        ord[j + 1] = ord[j]
        j -= 1
      }
      ord[j + 1] = cur
    }
  } else {
    ord.sort_by((ia, ib) => {
      let c = cmp_phys(topk_sel_phys(sel, ia), topk_sel_phys(sel, ib))
      if c != 0 {
        c
      } else if ia < ib {
        -1
      } else if ia > ib {
        1
      } else {
        0
      }
    })
  }
  let out = FixedArray::make(n, 0)
  for i in 0..<n {
    out[i] = topk_sel_phys(sel, ord[i])
  }
  out
}

///|
/// Latemat `PLimit(PSort)` / `PSort` selection over slot sort keys.
/// Returns the physical indices for rows `[offset, offset + out_len)` in final order.
pub fn topk_select_slots(
  cols : Array[@types.ColVec],
  slots : Array[Int32],
  items : Array[@plan.PSortItem],
  sel : FixedArray[Int32]?,
  n : Int32,
  offset : Int32,
  limit : Int32,
) -> FixedArray[Int32] {
  let out_len = @verified.topk_slice_bounds_safe(n, offset, limit)
  if out_len <= 0 {
    return FixedArray::make(0, 0)
  }
  let eff_off = if offset < 0 { 0 } else if offset > n { n } else { offset }
  let eff_lim = if limit < 0 { 0 } else { limit }
  let cap = @verified.topk_heap_capacity(n, eff_off, eff_lim)
  let cmp_phys = (pa, pb) => cmp_multi_slots(cols, slots, items, pa, pb)
  if cap >= n {
    let sorted = topk_sort_sel_phys(sel, n, cmp_phys)
    let out = FixedArray::make(out_len, 0)
    for t in 0..<out_len {
      out[t] = sorted[eff_off + t]
    }
    out
  } else {
    let top = topk_heap_select(n, cap, (ia, ib) => {
      let c = cmp_phys(topk_sel_phys(sel, ia), topk_sel_phys(sel, ib))
      if c != 0 {
        c < 0
      } else {
        ia < ib
      }
    })
    let out = FixedArray::make(out_len, 0)
    for t in 0..<out_len {
      out[t] = topk_sel_phys(sel, top[eff_off + t])
    }
    out
  }
}

///|
/// Holistic group-id ordering with bounded Top-K heap.
/// Returns the full sorted gid array when `limit` is `None` or `s_hi >= n`;
/// otherwise returns the top `s_hi` gids in final order (length `s_hi`).
pub fn topk_sort_gids(
  active_gids : Array[Int32],
  n : Int32,
  offset : Int32,
  limit : Int32?,
  cmp_gid : (Int32, Int32) -> Int32,
) -> Array[Int32] {
  let s_lo = if offset < 0 { 0 } else if offset > n { n } else { offset }
  let out_len = match limit {
    Some(lim) => @verified.topk_slice_bounds_safe(n, offset, lim)
    None => n - s_lo
  }
  if out_len <= 0 {
    return []
  }
  let s_hi = s_lo + out_len
  let use_heap = match limit {
    Some(_) => s_hi < n
    None => false
  }
  if use_heap {
    let eff_lim = match limit {
      Some(lim) => if lim < 0 { 0 } else { lim }
      None => 0
    }
    let cap = @verified.topk_heap_capacity(n, s_lo, eff_lim)
    let top = topk_heap_select(n, cap, (ia, ib) => {
      let ga = active_gids[ia]
      let gb = active_gids[ib]
      let c = cmp_gid(ga, gb)
      if c != 0 {
        c < 0
      } else {
        ga < gb
      }
    })
    let out : Array[Int32] = Array::make(s_hi, 0)
    for t in 0..<s_hi {
      out[t] = active_gids[top[t]]
    }
    out
  } else {
    let ord : Array[Int32] = Array::make(n, 0)
    for i in 0..<n {
      ord[i] = i
    }
    if n <= 64 {
      for i in 1..<n {
        let cur = ord[i]
        let gc = active_gids[cur]
        let mut j = i - 1
        while j >= 0 {
          let gj = active_gids[ord[j]]
          let c = cmp_gid(gj, gc)
          let before = if c < 0 {
            true
          } else if c > 0 {
            false
          } else {
            gj < gc
          }
          if before {
            break
          }
          ord[j + 1] = ord[j]
          j -= 1
        }
        ord[j + 1] = cur
      }
    } else {
      ord.sort_by((ia, ib) => {
        let ga = active_gids[ia]
        let gb = active_gids[ib]
        let c = cmp_gid(ga, gb)
        if c != 0 {
          c
        } else if ga < gb {
          -1
        } else if ga > gb {
          1
        } else {
          0
        }
      })
    }
    let out : Array[Int32] = Array::make(n, 0)
    for i in 0..<n {
      out[i] = active_gids[ord[i]]
    }
    out
  }
}
