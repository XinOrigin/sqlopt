///|
/// Round 10 (`R10-2`): `LIKE 'prefix%'` range rewrite.
///
/// Rewrites `col LIKE 'prefix%'` (pure literal prefix, no `%`/`_` in prefix,
/// no `ESCAPE` clause in the engine) into `col >= 'prefix' AND col < succ(prefix)`
/// for known `TStr` columns. The rewrite is 3VL/NULL-preserving and only applies
/// to boolean predicate positions (`LFilter`, `LJoin.cond`, `LScan.pushed_preds`),
/// never under `Unary(Not, ...)` (`NOT LIKE` keeps its original evaluation).

///|
/// Extract the literal prefix from a pure-prefix LIKE pattern `prefix + "%" * m`
/// (`m >= 1`, `prefix` non-empty and containing no `%`/`_`).
/// Returns `None` for empty patterns, patterns without wildcards, leading `%`,
/// any `_`, or any non-`%` character after the first wildcard.
pub fn like_prefix_of_pattern(pattern : String) -> String? {
  let units = pattern.code_units()
  let n = units.length()
  if n == 0 {
    return None
  }
  let pct = '%'.to_int()
  let underscore = '_'.to_int()
  let mut k = -1
  for i in 0..<n {
    let u = units[i].to_int()
    if u == pct || u == underscore {
      k = i
      break
    }
  }
  if k <= 0 {
    return None
  }
  if units[k].to_int() != pct {
    return None
  }
  for i in k..<n {
    if units[i].to_int() != pct {
      return None
    }
  }
  Some(pattern.unsafe_substring(start=0, end=k))
}

///|
/// Lexicographic successor of a non-empty string under `lexical_compare`'s
/// UTF-16 code-unit order: find the rightmost code unit `< 0xFFFF`, increment it,
/// and truncate everything after it. Returns `None` when every code unit is
/// `0xFFFF` (no upper bound exists; callers emit only `col >= prefix`).
pub fn like_prefix_successor(prefix : String) -> String? {
  let units = prefix.code_units()
  let n = units.length()
  if n == 0 {
    return None
  }
  let mut j = n - 1
  while j >= 0 && units[j].to_int() == 0xFFFF {
    j -= 1
  }
  if j < 0 {
    return None
  }
  let sb = StringBuilder(capacity=n + 1)
  if j > 0 {
    sb.write_string(prefix.unsafe_substring(start=0, end=j))
  }
  sb.write_char(
    @verified.like_prefix_successor(units[j].to_int()).unsafe_to_char(),
  )
  Some(sb.to_string())
}

///|
fn like_lookup_col_type(
  cid : @plan.ColId,
  schema : Array[@plan.ColMeta],
) -> @types.DataType? {
  for c in schema {
    if c.col_id == cid {
      return Some(c.col_type)
    }
  }
  None
}

///|
fn like_rewrite_node(
  lhs : @plan.BExpr,
  rhs : @plan.BExpr,
  schema : Array[@plan.ColMeta],
) -> @plan.BExpr? {
  match (lhs, rhs) {
    (Col(cid), Lit(Str(pat))) => {
      match like_lookup_col_type(cid, schema) {
        Some(TStr) => ()
        _ => return None
      }
      match like_prefix_of_pattern(pat) {
        None => None
        Some(prefix) => {
          let lower = @plan.BExpr::Binary(
            op=@sql.BinOp::Ge,
            lhs,
            @plan.BExpr::Lit(@types.Value::Str(prefix)),
          )
          match like_prefix_successor(prefix) {
            Some(succ) =>
              Some(
                @plan.BExpr::Binary(
                  op=@sql.BinOp::And,
                  lower,
                  @plan.BExpr::Binary(
                    op=@sql.BinOp::Lt,
                    lhs,
                    @plan.BExpr::Lit(@types.Value::Str(succ)),
                  ),
                ),
              )
            None => Some(lower)
          }
        }
      }
    }
    _ => None
  }
}

///|
/// Rewrite `Like` nodes reachable through `AND`/`OR` boolean structure.
/// `Unary(Not, ...)` subtrees are intentionally left untouched (`NOT LIKE` 3VL).
fn like_rewrite_expr(
  expr : @plan.BExpr,
  schema : Array[@plan.ColMeta],
) -> @plan.BExpr {
  match expr {
    Binary(op=And, l, r) => {
      let nl = like_rewrite_expr(l, schema)
      let nr = like_rewrite_expr(r, schema)
      if physical_equal(nl, l) && physical_equal(nr, r) {
        expr
      } else {
        Binary(op=And, nl, nr)
      }
    }
    Binary(op=Or, l, r) => {
      let nl = like_rewrite_expr(l, schema)
      let nr = like_rewrite_expr(r, schema)
      if physical_equal(nl, l) && physical_equal(nr, r) {
        expr
      } else {
        Binary(op=Or, nl, nr)
      }
    }
    Binary(op=Like, l, r) =>
      match like_rewrite_node(l, r, schema) {
        Some(ne) => ne
        None => expr
      }
    _ => expr
  }
}

///|
fn like_rewrite_preds(
  preds : Array[@plan.BExpr],
  schema : Array[@plan.ColMeta],
) -> Array[@plan.BExpr] {
  let n = preds.length()
  for i in 0..<n {
    let rp = like_rewrite_expr(preds[i], schema)
    if !physical_equal(rp, preds[i]) {
      let out : Array[@plan.BExpr] = Array(capacity=n)
      for j in 0..<i {
        out.push(preds[j])
      }
      out.push(rp)
      for j in (i + 1)..<n {
        out.push(like_rewrite_expr(preds[j], schema))
      }
      return out
    }
  }
  preds
}

///|
fn like_join_schema(
  left : Array[@plan.ColMeta],
  right : Array[@plan.ColMeta],
) -> Array[@plan.ColMeta] {
  let out : Array[@plan.ColMeta] = Array(
    capacity=left.length() + right.length(),
  )
  for c in left {
    out.push(c)
  }
  for c in right {
    out.push(c)
  }
  out
}

///|
fn like_opt_expr_same(a : @plan.BExpr?, b : @plan.BExpr?) -> Bool {
  match (a, b) {
    (None, None) => true
    (Some(x), Some(y)) => physical_equal(x, y)
    _ => false
  }
}

///|
/// Rewrite pure-prefix `LIKE` predicates across a logical plan with structural sharing.
pub fn rewrite_like_prefix_plan(plan : @plan.LogicalPlan) -> @plan.LogicalPlan {
  match plan {
    LSingleRow(..) => plan
    LScan(rel_id~, table_name~, table_alias~, pushed_preds~, out_cols~) => {
      let np = like_rewrite_preds(pushed_preds, out_cols)
      if physical_equal(np, pushed_preds) {
        plan
      } else {
        LScan(rel_id~, table_name~, table_alias~, pushed_preds=np, out_cols~)
      }
    }
    LFilter(input~, pred~, out_cols~) => {
      let new_in = rewrite_like_prefix_plan(input)
      let new_pred = like_rewrite_expr(pred, input.schema())
      if physical_equal(new_in, input) && physical_equal(new_pred, pred) {
        plan
      } else {
        LFilter(input=new_in, pred=new_pred, out_cols~)
      }
    }
    LProject(input~, exprs~, out_cols~) => {
      let new_in = rewrite_like_prefix_plan(input)
      if physical_equal(new_in, input) {
        plan
      } else {
        LProject(input=new_in, exprs~, out_cols~)
      }
    }
    LJoin(left~, right~, kind~, cond~, out_cols~) => {
      let new_left = rewrite_like_prefix_plan(left)
      let new_right = rewrite_like_prefix_plan(right)
      let new_cond = match cond {
        Some(c) => {
          let nc = like_rewrite_expr(
            c,
            like_join_schema(left.schema(), right.schema()),
          )
          if physical_equal(nc, c) {
            cond
          } else {
            Some(nc)
          }
        }
        None => None
      }
      if physical_equal(new_left, left) &&
        physical_equal(new_right, right) &&
        like_opt_expr_same(new_cond, cond) {
        plan
      } else {
        LJoin(left=new_left, right=new_right, kind~, cond=new_cond, out_cols~)
      }
    }
    LAggregate(input~, group_keys~, aggs~, out_cols~) => {
      let new_in = rewrite_like_prefix_plan(input)
      if physical_equal(new_in, input) {
        plan
      } else {
        LAggregate(input=new_in, group_keys~, aggs~, out_cols~)
      }
    }
    LSort(input~, items~, out_cols~) => {
      let new_in = rewrite_like_prefix_plan(input)
      if physical_equal(new_in, input) {
        plan
      } else {
        LSort(input=new_in, items~, out_cols~)
      }
    }
    LWindow(input~, specs~, out_cols~) => {
      let new_in = rewrite_like_prefix_plan(input)
      if physical_equal(new_in, input) {
        plan
      } else {
        LWindow(input=new_in, specs~, out_cols~)
      }
    }
    LDistinct(input~, out_cols~) => {
      let new_in = rewrite_like_prefix_plan(input)
      if physical_equal(new_in, input) {
        plan
      } else {
        LDistinct(input=new_in, out_cols~)
      }
    }
    LLimit(input~, limit~, offset~, out_cols~) => {
      let new_in = rewrite_like_prefix_plan(input)
      if physical_equal(new_in, input) {
        plan
      } else {
        LLimit(input=new_in, limit~, offset~, out_cols~)
      }
    }
    LSetOp(first~, ops~, out_cols~) => {
      let nf = rewrite_like_prefix_plan(first)
      let nops : Array[(@sql.SetOpKind, @plan.LogicalPlan)] = Array(
        capacity=ops.length(),
      )
      let mut changed = !physical_equal(nf, first)
      for pair in ops {
        let nb = rewrite_like_prefix_plan(pair.1)
        if !physical_equal(nb, pair.1) {
          changed = true
        }
        nops.push((pair.0, nb))
      }
      if changed {
        LSetOp(first=nf, ops=nops, out_cols~)
      } else {
        plan
      }
    }
  }
}
