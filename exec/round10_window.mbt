///|
/// Round 10 (`R10-W3-02`): Verified window-function helpers.
/// - `window_rank_next`: ranking advance via `@verified.window_rank_advance`.

///|
/// `RANK` advances by the peer count, `DENSE_RANK` by one group.
/// Delegates to `@verified.window_rank_advance` within the verified `2^30 - 1`
/// bounds; falls back to plain addition outside them.
pub fn window_rank_next(rank : Int32, peers : Int32) -> Int32 {
  if rank >= 1 && rank <= 1073741823 && peers >= 1 && peers <= 1073741823 {
    @verified.window_rank_advance(rank, peers)
  } else {
    rank + peers
  }
}
