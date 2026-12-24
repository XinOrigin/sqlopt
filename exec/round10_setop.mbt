///|
/// Round 10 (`R10-W3-02`): Verified set-operation length and merge-progress helpers.
/// - `set_op_total_len`: bounded `n_left + n_right` via `@verified.set_op_union_all_len`.
/// - `set_op_merge_step`: linear merge remaining-count step via `@verified.set_op_merge_remaining`.

///|
/// Bounded sum of two row counts for `UNION ALL` preallocation and merge progress.
/// Delegates to `@verified.set_op_union_all_len` within the verified `2^30 - 1`
/// bounds; falls back to plain addition outside them.
pub fn set_op_total_len(n_left : Int32, n_right : Int32) -> Int32 {
  if n_left >= 0 &&
    n_left <= 1073741823 &&
    n_right >= 0 &&
    n_right <= 1073741823 {
    @verified.set_op_union_all_len(n_left, n_right)
  } else {
    n_left + n_right
  }
}

///|
/// Advance a linear two-way merge cursor by one element, returning the remaining
/// element count. Delegates to `@verified.set_op_merge_remaining` within the
/// verified `2^30 - 1` bounds; falls back to plain arithmetic outside them.
pub fn set_op_merge_step(
  left_rem : Int32,
  right_rem : Int32,
  take_left : Bool,
) -> Int32 {
  if left_rem >= 0 &&
    left_rem <= 1073741823 &&
    right_rem >= 0 &&
    right_rem <= 1073741823 &&
    (if take_left { left_rem > 0 } else { right_rem > 0 }) {
    @verified.set_op_merge_remaining(left_rem, right_rem, take_left)
  } else if take_left {
    left_rem - 1 + right_rem
  } else {
    left_rem + right_rem - 1
  }
}
