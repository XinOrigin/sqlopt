///|
/// ANALYZE only nominates a column. Only the current table's cached column
/// store can establish the non-null ascending order used by the executor.
/// Writes invalidate that store. Never build it just to plan a scan.
fn verified_clustered_column(
  tbl : @types.Table,
  table_stats : @stats.TableStats?,
) -> (Int32, @types.Value)? {
  match (table_stats, tbl.col_store) {
    (Some(ts), Some(ct)) if tbl.col_epoch != 0UL &&
      ct.nrows > 0 &&
      ct.nrows == tbl.row_count() &&
      ct.nrows == ts.row_count &&
      ct.sorted_asc.length() == tbl.columns.length() =>
      for i, col in tbl.columns {
        if ct.sorted_asc[i] {
          match lookup_col_stats_fast(ts, col.name) {
            Some(cs) if cs.is_sorted_asc && cs.null_count == 0 =>
              // The previous table's minimum may even have a different type.
              return Some((i, tbl.rows[0][i]))
            _ => ()
          }
        }
      }
    _ => ()
  }
  None
}
