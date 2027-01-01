///|
fn rows_boundary(
  bound : @sql.WindowBound[Int32],
  base : Int32,
  len : Int32,
) -> Int32 {
  match bound {
    UnboundedPreceding => 0
    Preceding(n) => @verified.window_rows_boundary(base, -n, len)
    CurrentRow => base
    Following(n) => @verified.window_rows_boundary(base, n, len)
    UnboundedFollowing => len
  }
}

///|
/// The complete ordering key defines a peer group. An empty key makes every
/// row a peer when ORDER BY is absent.
fn window_peer_end(
  keyed : Array[(Array[@types.Value], Int32)],
  pos : Int32,
) -> Int32 {
  let mut end = @verified.window_frame_end(0, keyed.length(), pos)
  while end < keyed.length() && group_keys_equiv(keyed[end].0, keyed[pos].0) {
    end += 1
  }
  end
}

///|
/// Find the first key at (start) or strictly beyond (end) the threshold in
/// sort order. A non-numeric current key uses its peer group for either edge.
fn range_boundary(
  bound : @sql.WindowBound[Double],
  keyed : Array[(Array[@types.Value], Int32)],
  pos : Int32,
  peer_end : Int32,
  cursor : Int32,
  asc : Bool,
  exclusive~ : Bool,
) -> Int32 {
  let peer_edge = if exclusive { peer_end } else { pos }
  let distance = match bound {
    UnboundedPreceding => return 0
    UnboundedFollowing => return keyed.length()
    CurrentRow => return peer_edge
    Preceding(n) | Following(n) => n
  }
  // The binder requires a single key for offset bounds.
  guard keyed[pos].0[0].as_float() is Some(x) else { return peer_edge }
  // SQLite frame boundaries use addition in both sort directions. Moving
  // the offset across a comparison can change which decimal keys qualify.
  let shift_candidate = match bound {
    Preceding(_) => asc
    _ => !asc
  }
  let target = @types.Value::Float(
    if shift_candidate {
      x
    } else {
      x + distance
    },
  )
  let mut edge = cursor
  while edge < keyed.length() {
    let key = keyed[edge].0[0]
    let candidate = if shift_candidate && key.as_float() is Some(y) {
      @types.Value::Float(y + distance)
    } else {
      key
    }
    let cmp = @types.value_order_cmp(candidate, target, asc)
    if cmp > 0 || (cmp == 0 && !exclusive) {
      break
    }
    edge += 1
  }
  edge
}

///|
/// A sliding frame needs inverse updates. Keep integers exact and track how
/// many floats remain so that SUM can return to an integer after a slide.
priv struct WindowAggregate {
  mut count : Int32
  mut integers : Int64
  mut floats : Int32
  mut total : Double
  mut correction : Double
}

///|
fn WindowAggregate::adjust(
  self : WindowAggregate,
  value : @types.Value,
  direction : Int32,
) -> Unit {
  if value is Null {
    return
  }
  self.count += direction
  match value {
    Int(n) => self.integers += n.to_int64() * direction.to_int64()
    Float(x) => {
      self.floats += direction
      if self.floats == 0 {
        self.total = 0.0
        self.correction = 0.0
        return
      }
      // Neumaier compensation retains small terms when large values leave.
      let term = if direction > 0 { x } else { -x }
      let next = self.total + term
      self.correction += if self.total.abs() >= term.abs() {
        self.total - next + term
      } else {
        term - next + self.total
      }
      self.total = next
    }
    _ => ()
  }
}

///|
fn WindowAggregate::result(
  self : WindowAggregate,
  func : @sql.WindowFunc,
) -> @types.Value {
  if func is (Count | CountStar) {
    return Int(self.count)
  }
  if self.count == 0 {
    return Null
  }
  if func is Sum && self.floats == 0 {
    return Int(self.integers.to_int())
  }
  let total = self.integers.to_double() + (self.total + self.correction)
  Float(if func is Avg { total / self.count.to_double() } else { total })
}

///|
/// Frame edges move forward in partition order. Evaluate arguments once,
/// then add/remove each value at most once, including for disjoint frames.
fn exec_window_frame(
  frame : @sql.WindowFrame,
  spec : @plan.PWindowSpec,
  keyed : Array[(Array[@types.Value], Int32)],
  result : Array[@types.Value],
  eval_arg : (Int32) -> @types.Value raise @types.SqlOptError,
) -> Unit raise @types.SqlOptError {
  let len = keyed.length()
  let values : Array[@types.Value] = Array(capacity=len)
  for pair in keyed {
    values.push(eval_arg(pair.1))
  }
  let state : WindowAggregate = {
    count: 0,
    integers: 0L,
    floats: 0,
    total: 0.0,
    correction: 0.0,
  }
  let mut left = 0
  let mut right = 0
  let asc = spec.order_by.is_empty() || spec.order_by[0].asc
  let mut pos = 0
  while pos < len {
    let (start, stop, next) = match frame {
      Rows(lo, hi) =>
        (rows_boundary(lo, pos, len), rows_boundary(hi, pos + 1, len), pos + 1)
      Range(lo, hi) => {
        let end = window_peer_end(keyed, pos)
        let start = range_boundary(
          lo,
          keyed,
          pos,
          end,
          left,
          asc,
          exclusive=false,
        )
        let stop = range_boundary(
          hi,
          keyed,
          pos,
          end,
          right,
          asc,
          exclusive=true,
        )
        (start, stop, end)
      }
    }
    let limit = @verified.window_exclusive_end(start, stop, len)
    while left < start && left < right {
      state.adjust(values[left], -1)
      left += 1
    }
    left = start
    if right < start {
      right = start
    }
    while right < limit {
      state.adjust(values[right], 1)
      right += 1
    }
    let value = state.result(spec.func)
    for j in pos..<next {
      result[keyed[j].1] = value
    }
    pos = next
  }
}
