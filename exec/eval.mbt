///|
/// Physical Expression Evaluator (ANSI 3-valued logic, LIKE, aggregates, subqueries).

///|
/// SQL `LIKE` pattern matcher supporting `%` (0+ chars) and `_` (1 char).
pub fn match_like(text : String, pattern : String) -> Bool {
  @plan.match_like(text, pattern)
}

///|
pub fn value_to_tribool(v : @types.Value) -> @types.TriBool {
  @plan.value_to_tribool(v)
}

///|
pub fn tribool_to_value(tb : @types.TriBool) -> @types.Value {
  @plan.tribool_to_value(tb)
}

///|
/// Evaluate a `PExpr` on `row` with optional correlated `outer_env` bindings.
pub fn eval_pexpr(
  expr : @plan.PExpr,
  row : Array[@types.Value],
  outer_env : Map[@plan.ColId, @types.Value],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> @types.Value raise @types.SqlOptError {
  match expr {
    PLit(v) => v
    PSlot(idx) => row[idx]
    POuter(cid) =>
      match outer_env.get(cid) {
        Some(v) => v
        None => Null
      }
    PUnary(op=Neg, e) =>
      match eval_pexpr(e, row, outer_env, catalog, stats) {
        Null => Null
        Int(v) => Int(-v)
        Float(v) => Float(-v)
        _ => raise @types.ExecError("Unary '-' requires numeric operand")
      }
    PUnary(op=Not, PBinary(op=Like, l, r)) => {
      let lv = eval_pexpr(l, row, outer_env, catalog, stats)
      let rv = eval_pexpr(r, row, outer_env, catalog, stats)
      let is_null = lv is Null || rv is Null
      let matched = if is_null {
        false
      } else {
        match (lv, rv) {
          (Str(s), Str(pat)) => match_like(s, pat)
          _ => raise @types.ExecError("LIKE requires string operands")
        }
      }
      match @verified.like_not_prefix_3vl(matched, is_null) {
        0 => Bool(false)
        1 => Bool(true)
        _ => Null
      }
    }
    PUnary(op=Not, e) => {
      let tb = value_to_tribool(eval_pexpr(e, row, outer_env, catalog, stats))
      tribool_to_value(tb.not())
    }
    PUnary(op=IsNull, e) =>
      Bool(eval_pexpr(e, row, outer_env, catalog, stats) is Null)
    PUnary(op=IsNotNull, e) =>
      Bool(!(eval_pexpr(e, row, outer_env, catalog, stats) is Null))
    PBinary(op=And, l, r) => {
      let lt = value_to_tribool(eval_pexpr(l, row, outer_env, catalog, stats))
      if lt == False {
        return Bool(false)
      }
      let rt = value_to_tribool(eval_pexpr(r, row, outer_env, catalog, stats))
      tribool_to_value(lt.and_(rt))
    }
    PBinary(op=Or, l, r) => {
      let lt = value_to_tribool(eval_pexpr(l, row, outer_env, catalog, stats))
      if lt == True {
        return Bool(true)
      }
      let rt = value_to_tribool(eval_pexpr(r, row, outer_env, catalog, stats))
      tribool_to_value(lt.or_(rt))
    }
    PBinary(op~, l, r) => {
      let lv = eval_pexpr(l, row, outer_env, catalog, stats)
      let rv = eval_pexpr(r, row, outer_env, catalog, stats)
      eval_binary_values(op, lv, rv)
    }
    PInList(expr=e, negated~, list~) => {
      let lhs = eval_pexpr(e, row, outer_env, catalog, stats)
      if lhs is Null {
        return Null
      }
      match lhs {
        Int(x) =>
          match in_list_eval_int_literals(list, x, negated) {
            Some(b) => return Bool(b)
            None => ()
          }
        _ => ()
      }
      let mut saw_unknown = false
      for item in list {
        let rhs = eval_pexpr(item, row, outer_env, catalog, stats)
        match @types.sql_eq(lhs, rhs) {
          True => return Bool(!negated)
          False => ()
          Unknown => saw_unknown = true
        }
      }
      if saw_unknown {
        Null
      } else {
        Bool(negated)
      }
    }
    PCaseWhen(branches~, else_expr~) => {
      for b in branches {
        let cond = value_to_tribool(
          eval_pexpr(b.0, row, outer_env, catalog, stats),
        )
        if cond == True {
          return eval_pexpr(b.1, row, outer_env, catalog, stats)
        }
      }
      match else_expr {
        Some(el) => eval_pexpr(el, row, outer_env, catalog, stats)
        None => Null
      }
    }
    PCoalesce(args) => {
      for a in args {
        let v = eval_pexpr(a, row, outer_env, catalog, stats)
        if !(v is Null) {
          return v
        }
      }
      Null
    }
    PExistsSubq(negated~, outer_bindings~, subplan~) => {
      stats.subquery_evals += 1
      let child_env : Map[@plan.ColId, @types.Value] = Map([])
      for k, v in outer_env {
        child_env[k] = v
      }
      for b in outer_bindings {
        child_env[b.0] = row[b.1]
      }
      let sub_rows = exec_plan_rows(subplan, child_env, catalog, stats)
      let non_empty = sub_rows.length() > 0
      Bool(if negated { !non_empty } else { non_empty })
    }
    PInSubq(expr=e, negated~, outer_bindings~, subplan~) => {
      let lhs = eval_pexpr(e, row, outer_env, catalog, stats)
      stats.subquery_evals += 1
      let child_env : Map[@plan.ColId, @types.Value] = Map([])
      for k, v in outer_env {
        child_env[k] = v
      }
      for b in outer_bindings {
        child_env[b.0] = row[b.1]
      }
      let sub_rows = exec_plan_rows(subplan, child_env, catalog, stats)
      if sub_rows.length() == 0 {
        // ANSI SQL: `NULL IN (empty)` is FALSE, `NULL NOT IN (empty)` is TRUE!
        return Bool(negated)
      }
      if lhs is Null {
        return Null
      }
      let mut saw_unknown = false
      for sr in sub_rows {
        let rhs = sr[0]
        match @types.sql_eq(lhs, rhs) {
          True => return Bool(!negated)
          False => ()
          Unknown => saw_unknown = true
        }
      }
      if saw_unknown {
        Null
      } else {
        Bool(negated)
      }
    }
  }
}

///|
pub fn eval_predicate(
  expr : @plan.PExpr,
  row : Array[@types.Value],
  outer_env : Map[@plan.ColId, @types.Value],
  catalog : @types.Catalog,
  stats : @types.ExecStats,
) -> Bool raise @types.SqlOptError {
  stats.predicate_evals += 1
  value_to_tribool(eval_pexpr(expr, row, outer_env, catalog, stats)).is_true()
}

///|
pub fn eval_binary_values(
  op : @sql.BinOp,
  lv : @types.Value,
  rv : @types.Value,
) -> @types.Value raise @types.SqlOptError {
  @plan.eval_binary_values(op, lv, rv)
}
