///|
/// Round 1 (`O1_Rewrite`) & Round 7+ (`O7_HolisticFusion`): Relational Algebraic Rewriter
/// - Constant folding & ANSI SQL three-valued boolean simplification (with `physical_equal` structural sharing)
/// - Correlated `EXISTS` / `NOT EXISTS` / `IN` / `NaN`-safe `NOT IN` subquery unnesting (`SemiJoin` / `AntiJoin`)
/// - Formally verified 6-state symbolic NULL-rejection outer-to-inner join conversion (`UInt64` bitmask fast path)
/// - Zero-allocation `UInt64` bitmask transitive equality predicate propagation (`a = b AND a = 5 => b = 5`)
/// - Filter pushdown into scans & joins (converting `Cross` joins into `Inner` joins)
/// - Register-passed `UInt64` bitmask top-down dead-column projection pruning (`0` `FixedArray` allocs when `max_cid < 63`)

///|
/// Unified 6-state `NullAbs` evaluator (`0=AlwaysNull, 1=AlwaysTrue, 2=AlwaysFalse, 3=AlwaysUnknown, 4=NeverTrue, 5=MayVary`)
/// using a 64-bit `null_bits` register mask (`null_mask_opt = None` when `max_cid < 63`, `Some(mask)` otherwise).
fn eval_null_abs(
  expr : @plan.BExpr,
  null_bits : UInt64,
  null_mask_opt : FixedArray[Bool]?,
) -> Int32 {
  match expr {
    Lit(Null) => 0
    Lit(Bool(true)) => 1
    Lit(Bool(false)) => 2
    Lit(_) => 5
    Col(cid) =>
      match null_mask_opt {
        None => {
          let id = cid.id
          if id >= 0 && id < 63 && ((null_bits >> id) & 1UL) != 0UL {
            0
          } else {
            5
          }
        }
        Some(m) =>
          if cid.id >= 0 && cid.id < m.length() && m[cid.id] {
            0
          } else {
            5
          }
      }
    OuterCol(_) => 5
    Unary(op=Neg, e) =>
      if eval_null_abs(e, null_bits, null_mask_opt) == 0 {
        0
      } else {
        5
      }
    Unary(op=IsNull, e) =>
      if eval_null_abs(e, null_bits, null_mask_opt) == 0 {
        1
      } else {
        5
      }
    Unary(op=IsNotNull, e) =>
      if eval_null_abs(e, null_bits, null_mask_opt) == 0 {
        2
      } else {
        5
      }
    Unary(op=Not, e) =>
      @verified.null_abs_not(eval_null_abs(e, null_bits, null_mask_opt))
    Binary(op=And, l, r) =>
      @verified.null_abs_and(
        eval_null_abs(l, null_bits, null_mask_opt),
        eval_null_abs(r, null_bits, null_mask_opt),
      )
    Binary(op=Or, l, r) =>
      @verified.null_abs_or(
        eval_null_abs(l, null_bits, null_mask_opt),
        eval_null_abs(r, null_bits, null_mask_opt),
      )
    Binary(op=Add | Sub | Mul | Div | Mod, l, r) =>
      if eval_null_abs(l, null_bits, null_mask_opt) == 0 ||
        eval_null_abs(r, null_bits, null_mask_opt) == 0 {
        0
      } else {
        5
      }
    Binary(op=Eq | Ne | Lt | Le | Gt | Ge | Like, l, r) =>
      if eval_null_abs(l, null_bits, null_mask_opt) == 0 ||
        eval_null_abs(r, null_bits, null_mask_opt) == 0 {
        3
      } else {
        5
      }
    InList(expr=e, ..) =>
      if eval_null_abs(e, null_bits, null_mask_opt) == 0 {
        3
      } else {
        5
      }
    Coalesce(args) => {
      for a in args {
        if eval_null_abs(a, null_bits, null_mask_opt) != 0 {
          return 5
        }
      }
      0
    }
    CaseWhen(..) | ExistsSubq(..) | InSubq(..) => 5
  }
}

///|
/// Return `true` if setting every column in `nullable_schema` to `NULL`
/// guarantees `pred` can NEVER evaluate to `TriBool::True`.
pub fn is_null_rejecting(
  pred : @plan.BExpr,
  nullable_schema : Array[@plan.ColMeta],
) -> Bool {
  let mut max_cid = 0
  for c in nullable_schema {
    if c.col_id.id > max_cid {
      max_cid = c.col_id.id
    }
  }
  if max_cid < 63 {
    @verified.null_abs_is_falsy(
      eval_null_abs(pred, schema_bits(nullable_schema), None),
    )
  } else {
    let null_mask = build_schema_mask(nullable_schema, max_cid)
    @verified.null_abs_is_falsy(eval_null_abs(pred, 0UL, Some(null_mask)))
  }
}

///|
/// Return `true` when `expr` is guaranteed to evaluate only to `Bool(_)` or `Null`
/// (ensuring boolean identity rewrites never skip `value_to_tribool` on non-boolean scalars).
fn is_bool_or_null_bexpr(expr : @plan.BExpr) -> Bool {
  match expr {
    Lit(Bool(_) | Null) => true
    Unary(op=Not | IsNull | IsNotNull, _) => true
    Binary(op=Eq | Ne | Lt | Le | Gt | Ge | Like | And | Or, _, _) => true
    InList(..) | ExistsSubq(..) | InSubq(..) => true
    _ => false
  }
}

///|
fn bexpr_may_error(expr : @plan.BExpr) -> Bool {
  match expr {
    Lit(_) | Col(_) | OuterCol(_) => false
    Unary(e, ..) => bexpr_may_error(e)
    Binary(op=Div | Mod | Like, _, _) => true
    Binary(l, r, ..) => bexpr_may_error(l) || bexpr_may_error(r)
    InList(expr=e, list~, ..) => {
      if bexpr_may_error(e) {
        return true
      }
      for it in list {
        if bexpr_may_error(it) {
          return true
        }
      }
      false
    }
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        if bexpr_may_error(b.0) || bexpr_may_error(b.1) {
          return true
        }
      }
      match else_expr {
        Some(el) => bexpr_may_error(el)
        None => false
      }
    }
    Coalesce(args) => {
      for a in args {
        if bexpr_may_error(a) {
          return true
        }
      }
      false
    }
    ExistsSubq(..) | InSubq(..) => true
  }
}

///|
fn opt_bexpr_same(a : @plan.BExpr?, b : @plan.BExpr?) -> Bool {
  match (a, b) {
    (None, None) => true
    (Some(x), Some(y)) => physical_equal(x, y)
    _ => false
  }
}

///|
/// Constant folding and ANSI SQL 3-valued boolean simplification with `physical_equal` structural sharing.
pub fn fold_expr(expr : @plan.BExpr) -> @plan.BExpr {
  match expr {
    Lit(_) | Col(_) | OuterCol(_) | ExistsSubq(..) | InSubq(..) => expr
    Unary(op~, e) => {
      let fe = fold_expr(e)
      match (op, fe) {
        (Not, Unary(op=Not, inner)) if is_bool_or_null_bexpr(inner) => inner
        (Not, Lit(Bool(b))) => Lit(Bool(!b))
        (Not, Lit(Null)) => Lit(Null)
        (Not, ExistsSubq(negated~, subquery~)) =>
          ExistsSubq(negated=!negated, subquery~)
        (Not, InSubq(expr=ie, negated~, subquery~)) =>
          InSubq(expr=ie, negated=!negated, subquery~)
        (Not, InList(expr=ie, negated~, list~)) =>
          InList(expr=ie, negated=!negated, list~)
        (IsNull, Lit(Null)) => Lit(Bool(true))
        (IsNull, Lit(_)) => Lit(Bool(false))
        (IsNotNull, Lit(Null)) => Lit(Bool(false))
        (IsNotNull, Lit(_)) => Lit(Bool(true))
        (Neg, Lit(Int(v))) =>
          if v == -2147483647 - 1 {
            if physical_equal(fe, e) {
              expr
            } else {
              Unary(op~, fe)
            }
          } else {
            Lit(Int(-v))
          }
        (Neg, Lit(Float(v))) => Lit(Float(-v))
        _ => if physical_equal(fe, e) { expr } else { Unary(op~, fe) }
      }
    }
    Binary(op=And, l, r) => {
      let fl = fold_expr(l)
      let fr = fold_expr(r)
      match (fl, fr) {
        (Lit(Bool(false)), _) => Lit(Bool(false))
        (_, Lit(Bool(false))) if !bexpr_may_error(fl) => Lit(Bool(false))
        (Lit(Bool(true)), x) | (x, Lit(Bool(true))) if is_bool_or_null_bexpr(x) =>
          x
        _ =>
          if is_bool_or_null_bexpr(fl) &&
            @plan.bexpr_eq(fl, fr) &&
            !bexpr_may_error(fl) {
            fl
          } else if physical_equal(fl, l) && physical_equal(fr, r) {
            expr
          } else {
            Binary(op=And, fl, fr)
          }
      }
    }
    Binary(op=Or, l, r) => {
      let fl = fold_expr(l)
      let fr = fold_expr(r)
      match (fl, fr) {
        (Lit(Bool(true)), _) => Lit(Bool(true))
        (_, Lit(Bool(true))) if !bexpr_may_error(fl) => Lit(Bool(true))
        (Lit(Bool(false)), x) | (x, Lit(Bool(false))) if is_bool_or_null_bexpr(
            x,
          ) => x
        _ =>
          if is_bool_or_null_bexpr(fl) &&
            @plan.bexpr_eq(fl, fr) &&
            !bexpr_may_error(fl) {
            fl
          } else if physical_equal(fl, l) && physical_equal(fr, r) {
            expr
          } else {
            Binary(op=Or, fl, fr)
          }
      }
    }
    Binary(op~, l, r) => {
      let fl = fold_expr(l)
      let fr = fold_expr(r)
      match (fl, fr) {
        (Lit(lv), Lit(rv)) => {
          // Guard against division/modulo by zero and INT32_MIN / -1 during compile-time folding
          let unsafe_div = match (op, lv, rv) {
            (Div | Mod, _, Int(0)) => true
            (Div, _, Float(0.0)) => true
            (Div | Mod, Int(a), Int(-1)) if a == -2147483647 - 1 => true
            _ => false
          }
          if unsafe_div {
            if physical_equal(fl, l) && physical_equal(fr, r) {
              expr
            } else {
              Binary(op~, fl, fr)
            }
          } else {
            let folded = Some(@plan.eval_binary_values(op, lv, rv)) catch {
              _ => None
            }
            match folded {
              Some(v) => Lit(v)
              None =>
                if physical_equal(fl, l) && physical_equal(fr, r) {
                  expr
                } else {
                  Binary(op~, fl, fr)
                }
            }
          }
        }
        _ =>
          if physical_equal(fl, l) && physical_equal(fr, r) {
            expr
          } else {
            Binary(op~, fl, fr)
          }
      }
    }
    InList(expr=e, negated~, list~) => {
      let fe = fold_expr(e)
      let n = list.length()
      if n == 1 {
        let f0 = fold_expr(list[0])
        let cmp_op : @sql.BinOp = if negated { Ne } else { Eq }
        return fold_expr(Binary(op=cmp_op, fe, f0))
      }
      for i in 0..<n {
        let fi = fold_expr(list[i])
        if !physical_equal(fi, list[i]) {
          let flist : Array[@plan.BExpr] = Array(capacity=n)
          for j in 0..<i {
            flist.push(list[j])
          }
          flist.push(fi)
          for j in (i + 1)..<n {
            flist.push(fold_expr(list[j]))
          }
          return InList(expr=fe, negated~, list=flist)
        }
      }
      if physical_equal(fe, e) {
        expr
      } else {
        InList(expr=fe, negated~, list~)
      }
    }
    CaseWhen(branches~, else_expr~) => {
      let n = branches.length()
      let mut any_changed = false
      for i in 0..<n {
        let b = branches[i]
        let fc = fold_expr(b.0)
        let fv = fold_expr(b.1)
        match fc {
          Lit(Bool(false)) | Lit(Null) | Lit(Bool(true)) => {
            any_changed = true
            break
          }
          _ =>
            if !physical_equal(fc, b.0) || !physical_equal(fv, b.1) {
              any_changed = true
              break
            }
        }
      }
      if !any_changed {
        match else_expr {
          None => return expr
          Some(el) => {
            let fel = fold_expr(el)
            if physical_equal(fel, el) {
              return expr
            } else {
              return CaseWhen(branches~, else_expr=Some(fel))
            }
          }
        }
      }
      let fb : Array[(@plan.BExpr, @plan.BExpr)] = []
      for b in branches {
        let fc = fold_expr(b.0)
        let fv = fold_expr(b.1)
        match fc {
          Lit(Bool(false)) | Lit(Null) => ()
          Lit(Bool(true)) =>
            if fb.length() == 0 {
              return fv
            } else {
              fb.push((fc, fv))
              return CaseWhen(branches=fb, else_expr=None)
            }
          _ => fb.push((fc, fv))
        }
      }
      let fel = match else_expr {
        Some(el) => Some(fold_expr(el))
        None => None
      }
      if fb.length() == 0 {
        match fel {
          Some(el) => el
          None => Lit(Null)
        }
      } else {
        CaseWhen(branches=fb, else_expr=fel)
      }
    }
    Coalesce(args) => {
      let n = args.length()
      let mut any_changed = n <= 1
      if !any_changed {
        for i in 0..<n {
          let a = args[i]
          let fa = fold_expr(a)
          match fa {
            Lit(Null) => {
              any_changed = true
              break
            }
            Lit(_) =>
              if i < n - 1 || !physical_equal(fa, a) {
                any_changed = true
                break
              }
            _ =>
              if !physical_equal(fa, a) {
                any_changed = true
                break
              }
          }
        }
      }
      if !any_changed {
        return expr
      }
      let fargs : Array[@plan.BExpr] = []
      for a in args {
        let fa = fold_expr(a)
        match fa {
          Lit(Null) => ()
          Lit(_) => {
            if fargs.length() == 0 {
              return fa
            }
            fargs.push(fa)
            return Coalesce(fargs)
          }
          _ => fargs.push(fa)
        }
      }
      if fargs.length() == 0 {
        Lit(Null)
      } else if fargs.length() == 1 {
        fargs[0]
      } else {
        Coalesce(fargs)
      }
    }
  }
}

///|
fn rewrite_outer_to_col_expr(expr : @plan.BExpr) -> @plan.BExpr {
  match expr {
    OuterCol(cid) => Col(cid)
    Lit(_) | Col(_) | ExistsSubq(..) | InSubq(..) => expr
    Unary(op~, e) => {
      let re = rewrite_outer_to_col_expr(e)
      if physical_equal(re, e) {
        expr
      } else {
        Unary(op~, re)
      }
    }
    Binary(op~, l, r) => {
      let rl = rewrite_outer_to_col_expr(l)
      let rr = rewrite_outer_to_col_expr(r)
      if physical_equal(rl, l) && physical_equal(rr, r) {
        expr
      } else {
        Binary(op~, rl, rr)
      }
    }
    InList(expr=e, negated~, list~) => {
      let re = rewrite_outer_to_col_expr(e)
      let n = list.length()
      for i in 0..<n {
        let ri = rewrite_outer_to_col_expr(list[i])
        if !physical_equal(ri, list[i]) {
          let rl : Array[@plan.BExpr] = Array(capacity=n)
          for j in 0..<i {
            rl.push(list[j])
          }
          rl.push(ri)
          for j in (i + 1)..<n {
            rl.push(rewrite_outer_to_col_expr(list[j]))
          }
          return InList(expr=re, negated~, list=rl)
        }
      }
      if physical_equal(re, e) {
        expr
      } else {
        InList(expr=re, negated~, list~)
      }
    }
    CaseWhen(branches~, else_expr~) => {
      let rb : Array[(@plan.BExpr, @plan.BExpr)] = Array(
        capacity=branches.length(),
      )
      let mut changed = false
      for b in branches {
        let rc = rewrite_outer_to_col_expr(b.0)
        let rv = rewrite_outer_to_col_expr(b.1)
        if !physical_equal(rc, b.0) || !physical_equal(rv, b.1) {
          changed = true
        }
        rb.push((rc, rv))
      }
      let rel = match else_expr {
        Some(el) => {
          let r = rewrite_outer_to_col_expr(el)
          if !physical_equal(r, el) {
            changed = true
          }
          Some(r)
        }
        None => None
      }
      if !changed {
        expr
      } else {
        CaseWhen(branches=rb, else_expr=rel)
      }
    }
    Coalesce(args) => {
      let n = args.length()
      for i in 0..<n {
        let ri = rewrite_outer_to_col_expr(args[i])
        if !physical_equal(ri, args[i]) {
          let ra : Array[@plan.BExpr] = Array(capacity=n)
          for j in 0..<i {
            ra.push(args[j])
          }
          ra.push(ri)
          for j in (i + 1)..<n {
            ra.push(rewrite_outer_to_col_expr(args[j]))
          }
          return Coalesce(ra)
        }
      }
      expr
    }
  }
}

///|
/// Collect `UInt64` bitmask of `OuterCol` IDs (`0..62`, with bit `63` sentinel for any other ID
/// so `outer_plan_col_bits(plan) != 0UL` is also an exact `plan_has_outer_col` test for all `max_cid`!).
fn outer_expr_col_bits(expr : @plan.BExpr) -> UInt64 {
  match expr {
    OuterCol(cid) => {
      let id = cid.id
      if id >= 0 && id < 63 {
        1UL << id
      } else {
        1UL << 63
      }
    }
    Lit(_) | Col(_) => 0UL
    Unary(e, ..) => outer_expr_col_bits(e)
    Binary(l, r, ..) => outer_expr_col_bits(l) | outer_expr_col_bits(r)
    InList(expr=e, list~, ..) => {
      let mut b = outer_expr_col_bits(e)
      for it in list {
        b = b | outer_expr_col_bits(it)
      }
      b
    }
    CaseWhen(branches~, else_expr~) => {
      let mut b = 0UL
      for br in branches {
        b = b | outer_expr_col_bits(br.0) | outer_expr_col_bits(br.1)
      }
      match else_expr {
        Some(el) => b | outer_expr_col_bits(el)
        None => b
      }
    }
    Coalesce(args) => {
      let mut b = 0UL
      for a in args {
        b = b | outer_expr_col_bits(a)
      }
      b
    }
    ExistsSubq(subquery~, ..) => outer_plan_col_bits(subquery)
    InSubq(expr=e, subquery~, ..) =>
      outer_expr_col_bits(e) | outer_plan_col_bits(subquery)
  }
}

///|
fn outer_plan_col_bits(plan : @plan.LogicalPlan) -> UInt64 {
  match plan {
    LSingleRow(..) => 0UL
    LScan(pushed_preds~, ..) => {
      let mut b = 0UL
      for p in pushed_preds {
        b = b | outer_expr_col_bits(p)
      }
      b
    }
    LFilter(input~, pred~, ..) =>
      outer_expr_col_bits(pred) | outer_plan_col_bits(input)
    LProject(input~, exprs~, ..) => {
      let mut b = outer_plan_col_bits(input)
      for pair in exprs {
        b = b | outer_expr_col_bits(pair.1)
      }
      b
    }
    LJoin(left~, right~, cond~, ..) => {
      let cb = match cond {
        Some(c) => outer_expr_col_bits(c)
        None => 0UL
      }
      cb | outer_plan_col_bits(left) | outer_plan_col_bits(right)
    }
    LAggregate(input~, group_keys~, aggs~, ..) => {
      let mut b = outer_plan_col_bits(input)
      for gk in group_keys {
        b = b | outer_expr_col_bits(gk.1)
      }
      for ag in aggs {
        match ag.arg {
          Some(a) => b = b | outer_expr_col_bits(a)
          None => ()
        }
      }
      b
    }
    LSort(input~, items~, ..) => {
      let mut b = outer_plan_col_bits(input)
      for it in items {
        b = b | outer_expr_col_bits(it.expr)
      }
      b
    }
    LWindow(input~, specs~, ..) => {
      let mut b = outer_plan_col_bits(input)
      for spec in specs {
        match spec.arg {
          Some(a) => b = b | outer_expr_col_bits(a)
          None => ()
        }
        for p in spec.partition_by {
          b = b | outer_expr_col_bits(p)
        }
        for it in spec.order_by {
          b = b | outer_expr_col_bits(it.expr)
        }
      }
      b
    }
    LDistinct(input~, ..) | LLimit(input~, ..) => outer_plan_col_bits(input)
    LSetOp(first~, ops~, ..) => {
      let mut b = outer_plan_col_bits(first)
      for pair in ops {
        b = b | outer_plan_col_bits(pair.1)
      }
      b
    }
  }
}

///|
/// Collect `UInt64` bitmask of `Col` IDs (plus correlated `OuterCol`s inside subqueries)
/// in a single register pass (`0..62`, with bit `63` sentinel for out-of-range IDs).
fn expr_col_bits(expr : @plan.BExpr) -> UInt64 {
  match expr {
    Col(cid) => {
      let id = cid.id
      if id >= 0 && id < 63 {
        1UL << id
      } else {
        1UL << 63
      }
    }
    Lit(_) | OuterCol(_) => 0UL
    Unary(e, ..) => expr_col_bits(e)
    Binary(l, r, ..) => expr_col_bits(l) | expr_col_bits(r)
    InList(expr=e, list~, ..) => {
      let mut b = expr_col_bits(e)
      for it in list {
        b = b | expr_col_bits(it)
      }
      b
    }
    CaseWhen(branches~, else_expr~) => {
      let mut b = 0UL
      for br in branches {
        b = b | expr_col_bits(br.0) | expr_col_bits(br.1)
      }
      match else_expr {
        Some(el) => b | expr_col_bits(el)
        None => b
      }
    }
    Coalesce(args) => {
      let mut b = 0UL
      for a in args {
        b = b | expr_col_bits(a)
      }
      b
    }
    ExistsSubq(subquery~, ..) => outer_plan_col_bits(subquery)
    InSubq(expr=e, subquery~, ..) =>
      expr_col_bits(e) | outer_plan_col_bits(subquery)
  }
}

///|
/// Zero-`Map` decomposition of a `SELECT` subquery for `EXISTS` / `NOT EXISTS` unnesting:
/// strips top-level `LProject` / `LDistinct` / `LSort` (which cannot alter row existence),
/// collects top-level `LFilter` predicates, and checks that `sub_core` contains no
/// `LAggregate`/`LLimit`/`LSingleRow` and no stray or grandparent `OuterCol`s.
fn extract_exists_subquery_fast(
  sub : @plan.LogicalPlan,
  outer_bits : UInt64,
  outer_mask_opt : FixedArray[Bool]?,
  max_cid : Int32,
) -> (@plan.LogicalPlan, Array[@plan.BExpr])? {
  let preds : Array[@plan.BExpr] = []
  let mut cur = sub
  let mut stripped_proj = false
  let mut saw_filter = false
  while true {
    match cur {
      LProject(input~, ..) if !stripped_proj && !saw_filter => {
        stripped_proj = true
        cur = input
      }
      LDistinct(input~, ..) | LSort(input~, ..) => cur = input
      LFilter(input~, pred~, ..) => {
        saw_filter = true
        @plan.split_conjuncts(pred, preds)
        cur = input
      }
      _ => break
    }
  }
  match cur {
    LAggregate(..) | LLimit(..) | LSingleRow(..) | LProject(..) | LWindow(..) =>
      return None
    _ => ()
  }
  if outer_plan_col_bits(cur) != 0UL {
    return None
  }
  let rewritten_preds : Array[@plan.BExpr] = Array(capacity=preds.length())
  match outer_mask_opt {
    None => {
      let avail_bits = schema_bits(cur.schema()) | outer_bits
      for p in preds {
        if @plan.contains_subquery(p) {
          return None
        }
        let ob = outer_expr_col_bits(p)
        if (ob & outer_bits) != ob {
          return None
        }
        let rp = fold_expr(rewrite_outer_to_col_expr(p))
        let cb = expr_col_bits(rp)
        if (cb & avail_bits) != cb {
          return None
        }
        rewritten_preds.push(rp)
      }
    }
    Some(outer_mask) => {
      let avail_mask = build_schema_mask(cur.schema(), max_cid)
      for i in 0..<outer_mask.length() {
        if outer_mask[i] {
          avail_mask[i] = true
        }
      }
      for p in preds {
        if @plan.contains_subquery(p) ||
          !outer_expr_covered_by_mask(p, outer_mask) {
          return None
        }
        let rp = fold_expr(rewrite_outer_to_col_expr(p))
        if !expr_covered_by_mask(rp, avail_mask) {
          return None
        }
        rewritten_preds.push(rp)
      }
    }
  }
  Some((cur, rewritten_preds))
}

///|
/// Zero-`Map` decomposition of `IN (SELECT rhs FROM ...)` for `SemiJoin` / `AntiJoin` unnesting.
fn extract_in_subquery_fast(
  sub : @plan.LogicalPlan,
  outer_bits : UInt64,
  outer_mask_opt : FixedArray[Bool]?,
  max_cid : Int32,
) -> (@plan.LogicalPlan, @plan.BExpr, Array[@plan.BExpr])? {
  let mut cur = sub
  while true {
    match cur {
      LDistinct(input~, ..) | LSort(input~, ..) => cur = input
      _ => break
    }
  }
  let (rhs_expr, after_proj) = match cur {
    LProject(input~, exprs~, ..) if exprs.length() == 1 => (exprs[0].1, input)
    _ => return None
  }
  if @plan.contains_subquery(rhs_expr) {
    return None
  }
  match outer_mask_opt {
    None => {
      let ob = outer_expr_col_bits(rhs_expr)
      if (ob & outer_bits) != ob {
        return None
      }
    }
    Some(outer_mask) =>
      if !outer_expr_covered_by_mask(rhs_expr, outer_mask) {
        return None
      }
  }
  let rewritten_rhs = fold_expr(rewrite_outer_to_col_expr(rhs_expr))
  match
    extract_exists_subquery_fast(
      after_proj, outer_bits, outer_mask_opt, max_cid,
    ) {
    Some((core_plan, preds)) => {
      let rhs_ok = match outer_mask_opt {
        None => {
          let avail_bits = schema_bits(core_plan.schema()) | outer_bits
          let cb = expr_col_bits(rewritten_rhs)
          (cb & avail_bits) == cb
        }
        Some(outer_mask) => {
          let avail_mask = build_schema_mask(core_plan.schema(), max_cid)
          for i in 0..<outer_mask.length() {
            if outer_mask[i] {
              avail_mask[i] = true
            }
          }
          expr_covered_by_mask(rewritten_rhs, avail_mask)
        }
      }
      if !rhs_ok {
        return None
      }
      Some((core_plan, rewritten_rhs, preds))
    }
    None => None
  }
}

///|
fn infer_bexpr_type_opt(
  expr : @plan.BExpr,
  schema : Array[@plan.ColMeta],
) -> @types.DataType? {
  match expr {
    Lit(v) => Some(v.data_type())
    Col(cid) => {
      for c in schema {
        if c.col_id == cid {
          return Some(c.col_type)
        }
      }
      None
    }
    _ => None
  }
}

///|
fn types_comparable_for_anti(
  a : @types.DataType?,
  b : @types.DataType?,
) -> Bool {
  match (a, b) {
    (Some(TInt | TFloat), Some(TInt | TFloat)) => true
    (Some(ta), Some(tb)) if ta != TNull && tb != TNull => ta == tb
    _ => false
  }
}

///|
fn is_finite_non_null_lit(v : @types.Value) -> Bool {
  match v {
    Null => false
    Float(f) => !f.is_nan()
    _ => true
  }
}

///|
/// Check if `expr` is provably `NOT NULL` AND `NOT NaN` given `schema` and active `conjuncts`
/// (required before unnesting `NOT IN` into `AntiJoin`, since both `NULL` and IEEE-754 `NaN`
/// evaluate `sql_eq` to `TriBool::Unknown` under ANSI 3VL!).
fn is_provably_not_null(
  expr : @plan.BExpr,
  schema : Array[@plan.ColMeta],
  conjuncts : Array[@plan.BExpr],
) -> Bool {
  match expr {
    Lit(v) => is_finite_non_null_lit(v)
    Col(cid) => {
      let mut is_float_col = false
      let mut schema_non_null = false
      for c in schema {
        if c.col_id == cid {
          if c.col_type == TFloat {
            is_float_col = true
          }
          if !c.nullable {
            schema_non_null = true
          }
          break
        }
      }
      if !is_float_col && schema_non_null {
        return true
      }
      for p in conjuncts {
        match p {
          Unary(op=IsNotNull, Col(pcid)) if pcid == cid && !is_float_col =>
            return true
          Binary(op=Eq | Ne | Lt | Le | Gt | Ge, Col(pcid), Lit(v))
          | Binary(op=Eq | Ne | Lt | Le | Gt | Ge, Lit(v), Col(pcid)) if pcid ==
            cid &&
            is_finite_non_null_lit(v) => return true
          _ => ()
        }
      }
      false
    }
    _ => false
  }
}

///|
/// Unified structural-sharing expression folding & zero-`Map` subquery unnesting pass
/// (`has_subq = false` elides subquery checks on `LFilter`; `max_cid < 63` uses `UInt64` bitmasks).
fn fold_and_unnest_plan_core(
  plan : @plan.LogicalPlan,
  max_cid : Int32,
  has_subq : Bool,
) -> @plan.LogicalPlan {
  match plan {
    LSingleRow(..) => plan
    LScan(rel_id~, table_name~, table_alias~, pushed_preds~, out_cols~) => {
      if pushed_preds.is_empty() {
        return plan
      }
      let n = pushed_preds.length()
      for i in 0..<n {
        let fi = fold_expr(pushed_preds[i])
        if !physical_equal(fi, pushed_preds[i]) {
          let fp : Array[@plan.BExpr] = Array(capacity=n)
          for j in 0..<i {
            fp.push(pushed_preds[j])
          }
          fp.push(fi)
          for j in (i + 1)..<n {
            fp.push(fold_expr(pushed_preds[j]))
          }
          return LScan(
            rel_id~,
            table_name~,
            table_alias~,
            pushed_preds=fp,
            out_cols~,
          )
        }
      }
      plan
    }
    LProject(input~, exprs~, out_cols~) => {
      let child = fold_and_unnest_plan_core(input, max_cid, has_subq)
      let n = exprs.length()
      for i in 0..<n {
        let fi = fold_expr(exprs[i].1)
        if !physical_equal(fi, exprs[i].1) {
          let fexprs : Array[(@plan.ColId, @plan.BExpr)] = Array(capacity=n)
          for j in 0..<i {
            fexprs.push(exprs[j])
          }
          fexprs.push((exprs[i].0, fi))
          for j in (i + 1)..<n {
            fexprs.push((exprs[j].0, fold_expr(exprs[j].1)))
          }
          return LProject(input=child, exprs=fexprs, out_cols~)
        }
      }
      if physical_equal(child, input) {
        plan
      } else {
        LProject(input=child, exprs~, out_cols~)
      }
    }
    LAggregate(input~, group_keys~, aggs~, out_cols~) => {
      let child = fold_and_unnest_plan_core(input, max_cid, has_subq)
      let ng = group_keys.length()
      let mut gk_changed = false
      for i in 0..<ng {
        if !physical_equal(fold_expr(group_keys[i].1), group_keys[i].1) {
          gk_changed = true
          break
        }
      }
      let fgk = if gk_changed {
        let arr : Array[(@plan.ColId, @plan.BExpr)] = Array(capacity=ng)
        for gk in group_keys {
          arr.push((gk.0, fold_expr(gk.1)))
        }
        arr
      } else {
        group_keys
      }
      let na = aggs.length()
      let mut ag_changed = false
      for i in 0..<na {
        match aggs[i].arg {
          Some(a) =>
            if !physical_equal(fold_expr(a), a) {
              ag_changed = true
              break
            }
          None => ()
        }
      }
      let faggs = if ag_changed {
        let arr : Array[@plan.AggSpec] = Array(capacity=na)
        for ag in aggs {
          let farg = match ag.arg {
            Some(a) => Some(fold_expr(a))
            None => None
          }
          arr.push({ ..ag, arg: farg, })
        }
        arr
      } else {
        aggs
      }
      if !gk_changed && !ag_changed && physical_equal(child, input) {
        plan
      } else {
        LAggregate(input=child, group_keys=fgk, aggs=faggs, out_cols~)
      }
    }
    LSort(input~, items~, out_cols~) => {
      let child = fold_and_unnest_plan_core(input, max_cid, has_subq)
      let n = items.length()
      for i in 0..<n {
        let fi = fold_expr(items[i].expr)
        if !physical_equal(fi, items[i].expr) {
          let fitems : Array[@plan.BoundSortItem] = Array(capacity=n)
          for j in 0..<i {
            fitems.push(items[j])
          }
          fitems.push({ expr: fi, asc: items[i].asc, })
          for j in (i + 1)..<n {
            fitems.push({ expr: fold_expr(items[j].expr), asc: items[j].asc, })
          }
          return LSort(input=child, items=fitems, out_cols~)
        }
      }
      if physical_equal(child, input) {
        plan
      } else {
        LSort(input=child, items~, out_cols~)
      }
    }
    LWindow(input~, specs~, out_cols~) => {
      let child = fold_and_unnest_plan_core(input, max_cid, has_subq)
      let mut changed = !physical_equal(child, input)
      let fspecs : Array[@plan.WindowSpec] = Array(capacity=specs.length())
      for spec in specs {
        let farg : @plan.BExpr? = match spec.arg {
          Some(a) => {
            let fa = fold_expr(a)
            if !physical_equal(fa, a) {
              changed = true
            }
            Some(fa)
          }
          None => None
        }
        let fpart : Array[@plan.BExpr] = Array(
          capacity=spec.partition_by.length(),
        )
        for p in spec.partition_by {
          let fp = fold_expr(p)
          if !physical_equal(fp, p) {
            changed = true
          }
          fpart.push(fp)
        }
        let ford : Array[@plan.BoundSortItem] = Array(
          capacity=spec.order_by.length(),
        )
        for o in spec.order_by {
          let fo = fold_expr(o.expr)
          if !physical_equal(fo, o.expr) {
            changed = true
          }
          ford.push({ expr: fo, asc: o.asc, })
        }
        fspecs.push({
          out_col: spec.out_col,
          func: spec.func,
          arg: farg,
          partition_by: fpart,
          order_by: ford,
        })
      }
      if !changed {
        plan
      } else {
        LWindow(input=child, specs=fspecs, out_cols~)
      }
    }
    LDistinct(input~, out_cols~) => {
      let child = fold_and_unnest_plan_core(input, max_cid, has_subq)
      if physical_equal(child, input) {
        plan
      } else {
        LDistinct(input=child, out_cols~)
      }
    }
    LLimit(input~, limit~, offset~, out_cols~) => {
      let child = fold_and_unnest_plan_core(input, max_cid, has_subq)
      if physical_equal(child, input) {
        plan
      } else {
        LLimit(input=child, limit~, offset~, out_cols~)
      }
    }
    LSetOp(first~, ops~, out_cols~) => {
      let nf = fold_and_unnest_plan_core(first, max_cid, has_subq)
      let nops : Array[(@sql.SetOpKind, @plan.LogicalPlan)] = []
      let mut changed = !physical_equal(nf, first)
      for pair in ops {
        let nb = fold_and_unnest_plan_core(pair.1, max_cid, has_subq)
        if !physical_equal(nb, pair.1) {
          changed = true
        }
        nops.push((pair.0, nb))
      }
      if changed {
        @plan.LogicalPlan::LSetOp(first=nf, ops=nops, out_cols~)
      } else {
        plan
      }
    }
    LJoin(left~, right~, kind~, cond~, out_cols~) => {
      let l = fold_and_unnest_plan_core(left, max_cid, has_subq)
      let r = fold_and_unnest_plan_core(right, max_cid, has_subq)
      let fc = match cond {
        Some(c) => {
          let folded = fold_expr(c)
          if physical_equal(folded, c) {
            cond
          } else {
            Some(folded)
          }
        }
        None => None
      }
      if physical_equal(l, left) &&
        physical_equal(r, right) &&
        opt_bexpr_same(fc, cond) {
        plan
      } else {
        LJoin(left=l, right=r, kind~, cond=fc, out_cols~)
      }
    }
    LFilter(input~, pred~, ..) => {
      let mut cur = fold_and_unnest_plan_core(input, max_cid, has_subq)
      let fpred = fold_expr(pred)
      if !has_subq || !@plan.contains_subquery(fpred) {
        if fpred is Lit(Bool(true)) {
          return cur
        }
        if physical_equal(cur, input) && physical_equal(fpred, pred) {
          return plan
        }
        return LFilter(input=cur, pred=fpred, out_cols=cur.schema())
      }
      let use_bits = max_cid >= 0 && max_cid < 63
      let outer_bits = if use_bits { schema_bits(cur.schema()) } else { 0UL }
      let outer_mask_opt : FixedArray[Bool]? = if use_bits {
        None
      } else {
        Some(build_schema_mask(cur.schema(), max_cid))
      }
      let raw_conjuncts : Array[@plan.BExpr] = []
      @plan.split_conjuncts(fpred, raw_conjuncts)
      let remaining : Array[@plan.BExpr] = []
      for conj in raw_conjuncts {
        match conj {
          ExistsSubq(negated~, subquery~) => {
            let sub_opt = fold_and_unnest_plan_core(subquery, max_cid, true)
            match
              extract_exists_subquery_fast(
                sub_opt, outer_bits, outer_mask_opt, max_cid,
              ) {
              Some((sub_core, sub_preds)) => {
                let jkind : @sql.JoinKind = if negated { Anti } else { Semi }
                let jcond : @plan.BExpr? = if sub_preds.length() == 0 {
                  None
                } else {
                  Some(@plan.combine_conjuncts(sub_preds))
                }
                cur = LJoin(
                  left=cur,
                  right=sub_core,
                  kind=jkind,
                  cond=jcond,
                  out_cols=cur.schema(),
                )
              }
              None => remaining.push(ExistsSubq(negated~, subquery=sub_opt))
            }
          }
          InSubq(expr=lhs, negated~, subquery~) => {
            let flhs = fold_expr(lhs)
            let sub_opt = fold_and_unnest_plan_core(subquery, max_cid, true)
            match
              extract_in_subquery_fast(
                sub_opt, outer_bits, outer_mask_opt, max_cid,
              ) {
              Some((sub_core, rhs_expr, sub_preds)) => {
                let can_unnest = if !negated {
                  true
                } else {
                  is_provably_not_null(flhs, cur.schema(), raw_conjuncts) &&
                  is_provably_not_null(rhs_expr, sub_core.schema(), sub_preds) &&
                  types_comparable_for_anti(
                    infer_bexpr_type_opt(flhs, cur.schema()),
                    infer_bexpr_type_opt(rhs_expr, sub_core.schema()),
                  )
                }
                if can_unnest {
                  let jpreds : Array[@plan.BExpr] = Array(
                    capacity=1 + sub_preds.length(),
                  )
                  jpreds.push(fold_expr(Binary(op=Eq, flhs, rhs_expr)))
                  for sp in sub_preds {
                    jpreds.push(sp)
                  }
                  let jkind : @sql.JoinKind = if negated { Anti } else { Semi }
                  cur = LJoin(
                    left=cur,
                    right=sub_core,
                    kind=jkind,
                    cond=Some(@plan.combine_conjuncts(jpreds)),
                    out_cols=cur.schema(),
                  )
                } else {
                  remaining.push(InSubq(expr=flhs, negated~, subquery=sub_opt))
                }
              }
              None =>
                remaining.push(InSubq(expr=flhs, negated~, subquery=sub_opt))
            }
          }
          _ => remaining.push(conj)
        }
      }
      if remaining.length() == 0 {
        cur
      } else {
        LFilter(
          input=cur,
          pred=@plan.combine_conjuncts(remaining),
          out_cols=cur.schema(),
        )
      }
    }
  }
}

///|
fn fold_plan_no_subquery(plan : @plan.LogicalPlan) -> @plan.LogicalPlan {
  fold_and_unnest_plan_core(plan, 0, false)
}

///|
/// Pass 1: Recursively fold expressions and unnest `EXISTS` / `NOT EXISTS` / `IN` subqueries.
pub fn unnest_and_fold_plan(plan : @plan.LogicalPlan) -> @plan.LogicalPlan {
  let max_cid = scan_max_col_id_plan(plan, 0)
  fold_and_unnest_plan_core(plan, max_cid, true)
}

///|
fn append_unique_pred(preds : Array[@plan.BExpr], cand : @plan.BExpr) -> Unit {
  for p in preds {
    if physical_equal(p, cand) || @plan.bexpr_eq(p, cand) {
      return
    }
  }
  preds.push(cand)
}

///|
fn plan_has_subquery_fast(plan : @plan.LogicalPlan) -> Bool {
  match plan {
    LSingleRow(..) => false
    LScan(pushed_preds~, ..) => {
      for p in pushed_preds {
        if @plan.contains_subquery(p) {
          return true
        }
      }
      false
    }
    LFilter(input~, pred~, ..) =>
      @plan.contains_subquery(pred) || plan_has_subquery_fast(input)
    LProject(input~, exprs~, ..) => {
      for pair in exprs {
        if @plan.contains_subquery(pair.1) {
          return true
        }
      }
      plan_has_subquery_fast(input)
    }
    LJoin(left~, right~, cond~, ..) => {
      let c_sub = match cond {
        Some(c) => @plan.contains_subquery(c)
        None => false
      }
      c_sub || plan_has_subquery_fast(left) || plan_has_subquery_fast(right)
    }
    LAggregate(input~, group_keys~, aggs~, ..) => {
      for gk in group_keys {
        if @plan.contains_subquery(gk.1) {
          return true
        }
      }
      for ag in aggs {
        match ag.arg {
          Some(a) => if @plan.contains_subquery(a) { return true }
          None => ()
        }
      }
      plan_has_subquery_fast(input)
    }
    LSort(input~, items~, ..) => {
      for it in items {
        if @plan.contains_subquery(it.expr) {
          return true
        }
      }
      plan_has_subquery_fast(input)
    }
    LWindow(input~, specs~, ..) => {
      for spec in specs {
        match spec.arg {
          Some(a) => if @plan.contains_subquery(a) { return true }
          None => ()
        }
        for p in spec.partition_by {
          if @plan.contains_subquery(p) {
            return true
          }
        }
        for it in spec.order_by {
          if @plan.contains_subquery(it.expr) {
            return true
          }
        }
      }
      plan_has_subquery_fast(input)
    }
    LDistinct(input~, ..) | LLimit(input~, ..) => plan_has_subquery_fast(input)
    LSetOp(first~, ops~, ..) => {
      if plan_has_subquery_fast(first) {
        return true
      }
      for pair in ops {
        if plan_has_subquery_fast(pair.1) {
          return true
        }
      }
      false
    }
  }
}

///|
fn scan_max_col_id_expr(expr : @plan.BExpr, cur : Int32) -> Int32 {
  let mut m = cur
  match expr {
    Col(cid) | OuterCol(cid) => if cid.id > m { m = cid.id }
    Lit(_) => ()
    Unary(e, ..) => m = scan_max_col_id_expr(e, m)
    Binary(l, r, ..) => {
      m = scan_max_col_id_expr(l, m)
      m = scan_max_col_id_expr(r, m)
    }
    InList(expr=e, list~, ..) => {
      m = scan_max_col_id_expr(e, m)
      for it in list {
        m = scan_max_col_id_expr(it, m)
      }
    }
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        m = scan_max_col_id_expr(b.0, m)
        m = scan_max_col_id_expr(b.1, m)
      }
      match else_expr {
        Some(el) => m = scan_max_col_id_expr(el, m)
        None => ()
      }
    }
    Coalesce(args) =>
      for a in args {
        m = scan_max_col_id_expr(a, m)
      }
    ExistsSubq(subquery~, ..) => m = scan_max_col_id_plan(subquery, m)
    InSubq(expr=e, subquery~, ..) => {
      m = scan_max_col_id_expr(e, m)
      m = scan_max_col_id_plan(subquery, m)
    }
  }
  m
}

///|
fn scan_max_col_id_plan(plan : @plan.LogicalPlan, cur : Int32) -> Int32 {
  let mut m = cur
  for c in plan.schema() {
    if c.col_id.id > m {
      m = c.col_id.id
    }
  }
  match plan {
    LSingleRow(..) => m
    LScan(pushed_preds~, ..) => {
      for p in pushed_preds {
        m = scan_max_col_id_expr(p, m)
      }
      m
    }
    LFilter(input~, pred~, ..) =>
      scan_max_col_id_plan(input, scan_max_col_id_expr(pred, m))
    LProject(input~, exprs~, ..) => {
      for pair in exprs {
        if pair.0.id > m {
          m = pair.0.id
        }
        m = scan_max_col_id_expr(pair.1, m)
      }
      scan_max_col_id_plan(input, m)
    }
    LJoin(left~, right~, cond~, ..) => {
      match cond {
        Some(c) => m = scan_max_col_id_expr(c, m)
        None => ()
      }
      m = scan_max_col_id_plan(left, m)
      scan_max_col_id_plan(right, m)
    }
    LAggregate(input~, group_keys~, aggs~, ..) => {
      for gk in group_keys {
        if gk.0.id > m {
          m = gk.0.id
        }
        m = scan_max_col_id_expr(gk.1, m)
      }
      for ag in aggs {
        if ag.out_col.id > m {
          m = ag.out_col.id
        }
        match ag.arg {
          Some(a) => m = scan_max_col_id_expr(a, m)
          None => ()
        }
      }
      scan_max_col_id_plan(input, m)
    }
    LSort(input~, items~, ..) => {
      for it in items {
        m = scan_max_col_id_expr(it.expr, m)
      }
      scan_max_col_id_plan(input, m)
    }
    LWindow(input~, specs~, ..) => {
      for spec in specs {
        if spec.out_col.id > m {
          m = spec.out_col.id
        }
        match spec.arg {
          Some(a) => m = scan_max_col_id_expr(a, m)
          None => ()
        }
        for p in spec.partition_by {
          m = scan_max_col_id_expr(p, m)
        }
        for it in spec.order_by {
          m = scan_max_col_id_expr(it.expr, m)
        }
      }
      scan_max_col_id_plan(input, m)
    }
    LDistinct(input~, ..) | LLimit(input~, ..) => scan_max_col_id_plan(input, m)
    LSetOp(first~, ops~, ..) => {
      let mut m2 = scan_max_col_id_plan(first, m)
      for pair in ops {
        m2 = scan_max_col_id_plan(pair.1, m2)
      }
      m2
    }
  }
}

///|
fn mark_bexpr_cols_mask(expr : @plan.BExpr, mask : FixedArray[Bool]) -> Unit {
  match expr {
    Col(cid) => if cid.id >= 0 && cid.id < mask.length() { mask[cid.id] = true }
    Lit(_) | OuterCol(_) => ()
    Unary(e, ..) => mark_bexpr_cols_mask(e, mask)
    Binary(l, r, ..) => {
      mark_bexpr_cols_mask(l, mask)
      mark_bexpr_cols_mask(r, mask)
    }
    InList(expr=e, list~, ..) => {
      mark_bexpr_cols_mask(e, mask)
      for it in list {
        mark_bexpr_cols_mask(it, mask)
      }
    }
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        mark_bexpr_cols_mask(b.0, mask)
        mark_bexpr_cols_mask(b.1, mask)
      }
      match else_expr {
        Some(el) => mark_bexpr_cols_mask(el, mask)
        None => ()
      }
    }
    Coalesce(args) =>
      for a in args {
        mark_bexpr_cols_mask(a, mask)
      }
    ExistsSubq(subquery~, ..) => mark_outer_cols_in_plan_mask(subquery, mask)
    InSubq(expr=e, subquery~, ..) => {
      mark_bexpr_cols_mask(e, mask)
      mark_outer_cols_in_plan_mask(subquery, mask)
    }
  }
}

///|
fn mark_outer_cols_in_expr_mask(
  expr : @plan.BExpr,
  mask : FixedArray[Bool],
) -> Unit {
  match expr {
    OuterCol(cid) =>
      if cid.id >= 0 && cid.id < mask.length() {
        mask[cid.id] = true
      }
    Lit(_) | Col(_) => ()
    Unary(e, ..) => mark_outer_cols_in_expr_mask(e, mask)
    Binary(l, r, ..) => {
      mark_outer_cols_in_expr_mask(l, mask)
      mark_outer_cols_in_expr_mask(r, mask)
    }
    InList(expr=e, list~, ..) => {
      mark_outer_cols_in_expr_mask(e, mask)
      for it in list {
        mark_outer_cols_in_expr_mask(it, mask)
      }
    }
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        mark_outer_cols_in_expr_mask(b.0, mask)
        mark_outer_cols_in_expr_mask(b.1, mask)
      }
      match else_expr {
        Some(el) => mark_outer_cols_in_expr_mask(el, mask)
        None => ()
      }
    }
    Coalesce(args) =>
      for a in args {
        mark_outer_cols_in_expr_mask(a, mask)
      }
    ExistsSubq(subquery~, ..) => mark_outer_cols_in_plan_mask(subquery, mask)
    InSubq(expr=e, subquery~, ..) => {
      mark_outer_cols_in_expr_mask(e, mask)
      mark_outer_cols_in_plan_mask(subquery, mask)
    }
  }
}

///|
fn mark_outer_cols_in_plan_mask(
  plan : @plan.LogicalPlan,
  mask : FixedArray[Bool],
) -> Unit {
  match plan {
    LSingleRow(..) => ()
    LScan(pushed_preds~, ..) =>
      for p in pushed_preds {
        mark_outer_cols_in_expr_mask(p, mask)
      }
    LFilter(input~, pred~, ..) => {
      mark_outer_cols_in_expr_mask(pred, mask)
      mark_outer_cols_in_plan_mask(input, mask)
    }
    LProject(input~, exprs~, ..) => {
      for pair in exprs {
        mark_outer_cols_in_expr_mask(pair.1, mask)
      }
      mark_outer_cols_in_plan_mask(input, mask)
    }
    LJoin(left~, right~, cond~, ..) => {
      match cond {
        Some(c) => mark_outer_cols_in_expr_mask(c, mask)
        None => ()
      }
      mark_outer_cols_in_plan_mask(left, mask)
      mark_outer_cols_in_plan_mask(right, mask)
    }
    LAggregate(input~, group_keys~, aggs~, ..) => {
      for gk in group_keys {
        mark_outer_cols_in_expr_mask(gk.1, mask)
      }
      for ag in aggs {
        match ag.arg {
          Some(a) => mark_outer_cols_in_expr_mask(a, mask)
          None => ()
        }
      }
      mark_outer_cols_in_plan_mask(input, mask)
    }
    LSort(input~, items~, ..) => {
      for it in items {
        mark_outer_cols_in_expr_mask(it.expr, mask)
      }
      mark_outer_cols_in_plan_mask(input, mask)
    }
    LWindow(input~, specs~, ..) => {
      for spec in specs {
        match spec.arg {
          Some(a) => mark_outer_cols_in_expr_mask(a, mask)
          None => ()
        }
        for p in spec.partition_by {
          mark_outer_cols_in_expr_mask(p, mask)
        }
        for it in spec.order_by {
          mark_outer_cols_in_expr_mask(it.expr, mask)
        }
      }
      mark_outer_cols_in_plan_mask(input, mask)
    }
    LDistinct(input~, ..) | LLimit(input~, ..) =>
      mark_outer_cols_in_plan_mask(input, mask)
    LSetOp(first~, ops~, ..) => {
      mark_outer_cols_in_plan_mask(first, mask)
      for pair in ops {
        mark_outer_cols_in_plan_mask(pair.1, mask)
      }
    }
  }
}

///|
fn outer_cols_covered_by_mask(
  plan : @plan.LogicalPlan,
  avail : FixedArray[Bool],
) -> Bool {
  match plan {
    LSingleRow(..) => true
    LScan(pushed_preds~, ..) => {
      for p in pushed_preds {
        if !outer_expr_covered_by_mask(p, avail) {
          return false
        }
      }
      true
    }
    LFilter(input~, pred~, ..) =>
      outer_expr_covered_by_mask(pred, avail) &&
      outer_cols_covered_by_mask(input, avail)
    LProject(input~, exprs~, ..) => {
      for pair in exprs {
        if !outer_expr_covered_by_mask(pair.1, avail) {
          return false
        }
      }
      outer_cols_covered_by_mask(input, avail)
    }
    LJoin(left~, right~, cond~, ..) => {
      let c_ok = match cond {
        Some(c) => outer_expr_covered_by_mask(c, avail)
        None => true
      }
      c_ok &&
      outer_cols_covered_by_mask(left, avail) &&
      outer_cols_covered_by_mask(right, avail)
    }
    LAggregate(input~, group_keys~, aggs~, ..) => {
      for gk in group_keys {
        if !outer_expr_covered_by_mask(gk.1, avail) {
          return false
        }
      }
      for ag in aggs {
        match ag.arg {
          Some(a) => if !outer_expr_covered_by_mask(a, avail) { return false }
          None => ()
        }
      }
      outer_cols_covered_by_mask(input, avail)
    }
    LSort(input~, items~, ..) => {
      for it in items {
        if !outer_expr_covered_by_mask(it.expr, avail) {
          return false
        }
      }
      outer_cols_covered_by_mask(input, avail)
    }
    LWindow(input~, specs~, ..) => {
      for spec in specs {
        match spec.arg {
          Some(a) => if !outer_expr_covered_by_mask(a, avail) { return false }
          None => ()
        }
        for p in spec.partition_by {
          if !outer_expr_covered_by_mask(p, avail) {
            return false
          }
        }
        for it in spec.order_by {
          if !outer_expr_covered_by_mask(it.expr, avail) {
            return false
          }
        }
      }
      outer_cols_covered_by_mask(input, avail)
    }
    LDistinct(input~, ..) | LLimit(input~, ..) =>
      outer_cols_covered_by_mask(input, avail)
    LSetOp(first~, ops~, ..) => {
      if !outer_cols_covered_by_mask(first, avail) {
        return false
      }
      for pair in ops {
        if !outer_cols_covered_by_mask(pair.1, avail) {
          return false
        }
      }
      true
    }
  }
}

///|
fn outer_expr_covered_by_mask(
  expr : @plan.BExpr,
  avail : FixedArray[Bool],
) -> Bool {
  match expr {
    OuterCol(cid) => cid.id >= 0 && cid.id < avail.length() && avail[cid.id]
    Lit(_) | Col(_) => true
    Unary(e, ..) => outer_expr_covered_by_mask(e, avail)
    Binary(l, r, ..) =>
      outer_expr_covered_by_mask(l, avail) &&
      outer_expr_covered_by_mask(r, avail)
    InList(expr=e, list~, ..) => {
      if !outer_expr_covered_by_mask(e, avail) {
        return false
      }
      for it in list {
        if !outer_expr_covered_by_mask(it, avail) {
          return false
        }
      }
      true
    }
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        if !outer_expr_covered_by_mask(b.0, avail) ||
          !outer_expr_covered_by_mask(b.1, avail) {
          return false
        }
      }
      match else_expr {
        Some(el) => outer_expr_covered_by_mask(el, avail)
        None => true
      }
    }
    Coalesce(args) => {
      for a in args {
        if !outer_expr_covered_by_mask(a, avail) {
          return false
        }
      }
      true
    }
    ExistsSubq(subquery~, ..) => outer_cols_covered_by_mask(subquery, avail)
    InSubq(expr=e, subquery~, ..) =>
      outer_expr_covered_by_mask(e, avail) &&
      outer_cols_covered_by_mask(subquery, avail)
  }
}

///|
/// Fallback `FixedArray[Bool]` coverage test when `max_cid >= 63`.
fn expr_covered_by_mask(expr : @plan.BExpr, avail : FixedArray[Bool]) -> Bool {
  match expr {
    Col(cid) => cid.id >= 0 && cid.id < avail.length() && avail[cid.id]
    Lit(_) | OuterCol(_) => true
    Unary(e, ..) => expr_covered_by_mask(e, avail)
    Binary(l, r, ..) =>
      expr_covered_by_mask(l, avail) && expr_covered_by_mask(r, avail)
    InList(expr=e, list~, ..) => {
      if !expr_covered_by_mask(e, avail) {
        return false
      }
      for it in list {
        if !expr_covered_by_mask(it, avail) {
          return false
        }
      }
      true
    }
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        if !expr_covered_by_mask(b.0, avail) ||
          !expr_covered_by_mask(b.1, avail) {
          return false
        }
      }
      match else_expr {
        Some(el) => expr_covered_by_mask(el, avail)
        None => true
      }
    }
    Coalesce(args) => {
      for a in args {
        if !expr_covered_by_mask(a, avail) {
          return false
        }
      }
      true
    }
    ExistsSubq(subquery~, ..) => outer_cols_covered_by_mask(subquery, avail)
    InSubq(expr=e, subquery~, ..) =>
      expr_covered_by_mask(e, avail) &&
      outer_cols_covered_by_mask(subquery, avail)
  }
}

///|
fn is_propagatable_single_col_pred_fast(expr : @plan.BExpr) -> @plan.ColId? {
  match expr {
    Unary(op=IsNotNull, Col(c)) => Some(c)
    Binary(op=Eq | Ne | Lt | Le | Gt | Ge, Col(c), Lit(v)) if !(v is Null) =>
      Some(c)
    Binary(op=Eq | Ne | Lt | Le | Gt | Ge, Lit(v), Col(c)) if !(v is Null) =>
      Some(c)
    InList(expr=Col(c), list~, ..) => {
      for item in list {
        if !(item is Lit(_)) {
          return None
        }
      }
      Some(c)
    }
    _ => None
  }
}

///|
fn substitute_single_col_fast(
  expr : @plan.BExpr,
  from_cid : @plan.ColId,
  to_cid : @plan.ColId,
) -> @plan.BExpr {
  match expr {
    Col(c) => if c == from_cid { Col(to_cid) } else { expr }
    Lit(_) | OuterCol(_) => expr
    Unary(op~, e) => {
      let se = substitute_single_col_fast(e, from_cid, to_cid)
      if physical_equal(se, e) {
        expr
      } else {
        Unary(op~, se)
      }
    }
    Binary(op~, l, r) => {
      let sl = substitute_single_col_fast(l, from_cid, to_cid)
      let sr = substitute_single_col_fast(r, from_cid, to_cid)
      if physical_equal(sl, l) && physical_equal(sr, r) {
        expr
      } else {
        Binary(op~, sl, sr)
      }
    }
    InList(expr=e, negated~, list~) => {
      let se = substitute_single_col_fast(e, from_cid, to_cid)
      let n = list.length()
      for i in 0..<n {
        let si = substitute_single_col_fast(list[i], from_cid, to_cid)
        if !physical_equal(si, list[i]) {
          let nl : Array[@plan.BExpr] = Array(capacity=n)
          for j in 0..<i {
            nl.push(list[j])
          }
          nl.push(si)
          for j in (i + 1)..<n {
            nl.push(substitute_single_col_fast(list[j], from_cid, to_cid))
          }
          return InList(expr=se, negated~, list=nl)
        }
      }
      if physical_equal(se, e) {
        expr
      } else {
        InList(expr=se, negated~, list~)
      }
    }
    _ => expr
  }
}

///|
/// Zero-allocation fast-path & `UInt64` bitmask transitive equality filter inference
/// (`a = b AND a = 5 => b = 5`).
fn infer_transitive_predicates_fast(
  conjuncts : Array[@plan.BExpr],
  max_cid : Int32,
) -> Array[@plan.BExpr] {
  let n = conjuncts.length()
  if n <= 1 {
    return conjuncts
  }
  if max_cid >= 0 && max_cid < 63 {
    let mut eq_cols_bits = 0UL
    let mut prop_cols_bits = 0UL
    let mut has_dup = false
    for i in 0..<n {
      let c = conjuncts[i]
      if !has_dup {
        for j in 0..<i {
          if physical_equal(conjuncts[j], c) || @plan.bexpr_eq(conjuncts[j], c) {
            has_dup = true
            break
          }
        }
      }
      match c {
        Binary(op=Eq, Col(a), Col(b)) if a != b =>
          if a.id >= 0 && a.id < 63 && b.id >= 0 && b.id < 63 {
            eq_cols_bits = eq_cols_bits | (1UL << a.id) | (1UL << b.id)
          }
        _ =>
          match is_propagatable_single_col_pred_fast(c) {
            Some(sc) =>
              if sc.id >= 0 && sc.id < 63 {
                prop_cols_bits = prop_cols_bits | (1UL << sc.id)
              }
            None => ()
          }
      }
    }
    // Zero-allocation fast exit when no propagatable predicate touches any equality-edge column!
    if (eq_cols_bits & prop_cols_bits) == 0UL {
      if !has_dup {
        return conjuncts
      }
      let out : Array[@plan.BExpr] = Array(capacity=n)
      for c in conjuncts {
        append_unique_pred(out, c)
      }
      return out
    }
    let out : Array[@plan.BExpr] = Array(capacity=n + 4)
    let eq_edges : Array[(@plan.ColId, @plan.ColId)] = []
    for c in conjuncts {
      let prev_len = out.length()
      append_unique_pred(out, c)
      if out.length() > prev_len {
        match c {
          Binary(op=Eq, Col(a), Col(b)) if a != b => eq_edges.push((a, b))
          _ => ()
        }
      }
    }
    let base_len = out.length()
    for idx in 0..<base_len {
      let pred = out[idx]
      match is_propagatable_single_col_pred_fast(pred) {
        Some(src_cid) =>
          if src_cid.id >= 0 &&
            src_cid.id < 63 &&
            ((eq_cols_bits >> src_cid.id) & 1UL) != 0UL {
            let mut visited = 1UL << src_cid.id
            let mut changed = true
            while changed {
              changed = false
              for edge in eq_edges {
                let a = edge.0
                let b = edge.1
                if a.id >= 0 && a.id < 63 && b.id >= 0 && b.id < 63 {
                  let ba = 1UL << a.id
                  let bb = 1UL << b.id
                  if (visited & ba) != 0UL && (visited & bb) == 0UL {
                    visited = visited | bb
                    changed = true
                    let inferred = fold_expr(
                      substitute_single_col_fast(pred, src_cid, b),
                    )
                    append_unique_pred(out, inferred)
                  } else if (visited & bb) != 0UL && (visited & ba) == 0UL {
                    visited = visited | ba
                    changed = true
                    let inferred = fold_expr(
                      substitute_single_col_fast(pred, src_cid, a),
                    )
                    append_unique_pred(out, inferred)
                  }
                }
              }
            }
          }
        None => ()
      }
    }
    return out
  }
  // Fallback for wide queries (`max_cid >= 63`)
  let out : Array[@plan.BExpr] = Array(capacity=n)
  let mut has_col_eq = false
  let mut has_prop = false
  for c in conjuncts {
    append_unique_pred(out, c)
    match c {
      Binary(op=Eq, Col(a), Col(b)) if a != b => has_col_eq = true
      _ =>
        if is_propagatable_single_col_pred_fast(c) is Some(_) {
          has_prop = true
        }
    }
  }
  if !has_col_eq || !has_prop {
    return out
  }
  let eq_edges : Array[(@plan.ColId, @plan.ColId)] = []
  for c in out {
    match c {
      Binary(op=Eq, Col(a), Col(b)) if a != b => eq_edges.push((a, b))
      _ => ()
    }
  }
  let base_len = out.length()
  let mut visited_opt : FixedArray[Bool]? = None
  for idx in 0..<base_len {
    let pred = out[idx]
    match is_propagatable_single_col_pred_fast(pred) {
      Some(src_cid) =>
        if src_cid.id >= 0 && src_cid.id <= max_cid {
          let visited = match visited_opt {
            Some(v) => {
              for i in 0..<v.length() {
                v[i] = false
              }
              v
            }
            None => {
              let nv = FixedArray::make(max_cid + 1, false)
              visited_opt = Some(nv)
              nv
            }
          }
          let queue : Array[@plan.ColId] = [src_cid]
          visited[src_cid.id] = true
          let mut qi = 0
          while qi < queue.length() {
            let u = queue[qi]
            qi += 1
            for edge in eq_edges {
              if edge.0 == u &&
                edge.1.id >= 0 &&
                edge.1.id <= max_cid &&
                !visited[edge.1.id] {
                visited[edge.1.id] = true
                queue.push(edge.1)
                let inferred = fold_expr(
                  substitute_single_col_fast(pred, src_cid, edge.1),
                )
                append_unique_pred(out, inferred)
              } else if edge.1 == u &&
                edge.0.id >= 0 &&
                edge.0.id <= max_cid &&
                !visited[edge.0.id] {
                visited[edge.0.id] = true
                queue.push(edge.0)
                let inferred = fold_expr(
                  substitute_single_col_fast(pred, src_cid, edge.0),
                )
                append_unique_pred(out, inferred)
              }
            }
          }
        }
      None => ()
    }
  }
  out
}

///|
fn build_schema_mask(
  schema : Array[@plan.ColMeta],
  max_cid : Int32,
) -> FixedArray[Bool] {
  let m = FixedArray::make(max_cid + 1, false)
  for c in schema {
    if c.col_id.id >= 0 && c.col_id.id <= max_cid {
      m[c.col_id.id] = true
    }
  }
  m
}

///|
fn schema_bits(schema : Array[@plan.ColMeta]) -> UInt64 {
  let mut bits = 0UL
  for c in schema {
    let id = c.col_id.id
    if id >= 0 && id < 63 {
      bits = bits | (1UL << id)
    }
  }
  bits
}

///|
fn subst_col_pairs(
  expr : @plan.BExpr,
  pairs : Array[(@plan.ColId, @plan.BExpr)],
) -> @plan.BExpr {
  match expr {
    Col(cid) => {
      for p in pairs {
        if p.0 == cid {
          return p.1
        }
      }
      expr
    }
    Lit(_) | OuterCol(_) | ExistsSubq(..) | InSubq(..) => expr
    Unary(op~, e) => {
      let se = subst_col_pairs(e, pairs)
      if physical_equal(se, e) {
        expr
      } else {
        Unary(op~, se)
      }
    }
    Binary(op~, l, r) => {
      let sl = subst_col_pairs(l, pairs)
      let sr = subst_col_pairs(r, pairs)
      if physical_equal(sl, l) && physical_equal(sr, r) {
        expr
      } else {
        Binary(op~, sl, sr)
      }
    }
    InList(expr=e, negated~, list~) => {
      let se = subst_col_pairs(e, pairs)
      let n = list.length()
      for i in 0..<n {
        let si = subst_col_pairs(list[i], pairs)
        if !physical_equal(si, list[i]) {
          let nl : Array[@plan.BExpr] = Array(capacity=n)
          for j in 0..<i {
            nl.push(list[j])
          }
          nl.push(si)
          for j in (i + 1)..<n {
            nl.push(subst_col_pairs(list[j], pairs))
          }
          return InList(expr=se, negated~, list=nl)
        }
      }
      if physical_equal(se, e) {
        expr
      } else {
        InList(expr=se, negated~, list~)
      }
    }
    CaseWhen(branches~, else_expr~) => {
      let nb : Array[(@plan.BExpr, @plan.BExpr)] = Array(
        capacity=branches.length(),
      )
      let mut changed = false
      for b in branches {
        let sc = subst_col_pairs(b.0, pairs)
        let sv = subst_col_pairs(b.1, pairs)
        if !physical_equal(sc, b.0) || !physical_equal(sv, b.1) {
          changed = true
        }
        nb.push((sc, sv))
      }
      let nel = match else_expr {
        Some(el) => {
          let s = subst_col_pairs(el, pairs)
          if !physical_equal(s, el) {
            changed = true
          }
          Some(s)
        }
        None => None
      }
      if !changed {
        expr
      } else {
        CaseWhen(branches=nb, else_expr=nel)
      }
    }
    Coalesce(args) => {
      let n = args.length()
      for i in 0..<n {
        let si = subst_col_pairs(args[i], pairs)
        if !physical_equal(si, args[i]) {
          let na : Array[@plan.BExpr] = Array(capacity=n)
          for j in 0..<i {
            na.push(args[j])
          }
          na.push(si)
          for j in (i + 1)..<n {
            na.push(subst_col_pairs(args[j], pairs))
          }
          return Coalesce(na)
        }
      }
      expr
    }
  }
}

///|
fn combine_join_schemas(
  ls : Array[@plan.ColMeta],
  rs : Array[@plan.ColMeta],
  right_nullable : Bool,
) -> Array[@plan.ColMeta] {
  let comb : Array[@plan.ColMeta] = Array(capacity=ls.length() + rs.length())
  for c in ls {
    comb.push(c)
  }
  if right_nullable {
    for c in rs {
      comb.push(if c.nullable { c } else { { ..c, nullable: true, } })
    }
  } else {
    for c in rs {
      comb.push(c)
    }
  }
  comb
}

///|
fn combine_join_schemas_kind(
  ls : Array[@plan.ColMeta],
  rs : Array[@plan.ColMeta],
  kind : @sql.JoinKind,
) -> Array[@plan.ColMeta] {
  let left_nullable = kind == Right || kind == Full
  let right_nullable = kind == Left || kind == Full
  let comb : Array[@plan.ColMeta] = Array(capacity=ls.length() + rs.length())
  for c in ls {
    comb.push(
      if left_nullable && !c.nullable {
        { ..c, nullable: true, }
      } else {
        c
      },
    )
  }
  for c in rs {
    comb.push(
      if right_nullable && !c.nullable {
        { ..c, nullable: true, }
      } else {
        c
      },
    )
  }
  comb
}

///|
fn pushdown_predicates_fast(
  plan : @plan.LogicalPlan,
  incoming_preds : Array[@plan.BExpr],
  max_cid : Int32,
  already_folded : Bool,
) -> @plan.LogicalPlan {
  match plan {
    LSingleRow(..) =>
      if incoming_preds.is_empty() {
        plan
      } else {
        LFilter(
          input=plan,
          pred=@plan.combine_conjuncts(incoming_preds),
          out_cols=plan.schema(),
        )
      }
    LScan(rel_id~, table_name~, table_alias~, pushed_preds~, out_cols~) => {
      if incoming_preds.is_empty() && pushed_preds.length() <= 1 {
        return plan
      }
      if pushed_preds.is_empty() && incoming_preds.length() == 1 {
        let p0 = incoming_preds[0]
        if @plan.contains_subquery(p0) {
          return LFilter(input=plan, pred=p0, out_cols~)
        } else {
          return LScan(
            rel_id~,
            table_name~,
            table_alias~,
            pushed_preds=[p0],
            out_cols~,
          )
        }
      }
      let pushable : Array[@plan.BExpr] = Array(
        capacity=pushed_preds.length() + incoming_preds.length(),
      )
      let mut above_opt : Array[@plan.BExpr]? = None
      for p in pushed_preds {
        append_unique_pred(pushable, p)
      }
      for p in incoming_preds {
        if @plan.contains_subquery(p) {
          let ab = match above_opt {
            Some(a) => a
            None => {
              let na : Array[@plan.BExpr] = []
              above_opt = Some(na)
              na
            }
          }
          append_unique_pred(ab, p)
        } else {
          append_unique_pred(pushable, p)
        }
      }
      let merged = infer_transitive_predicates_fast(pushable, max_cid)
      let scan_node = @plan.LogicalPlan::LScan(
        rel_id~,
        table_name~,
        table_alias~,
        pushed_preds=merged,
        out_cols~,
      )
      match above_opt {
        None => scan_node
        Some(above) =>
          LFilter(
            input=scan_node,
            pred=@plan.combine_conjuncts(above),
            out_cols~,
          )
      }
    }
    LFilter(input~, pred~, ..) => {
      let fpred = if already_folded { pred } else { fold_expr(pred) }
      if incoming_preds.is_empty() && !(fpred is Binary(op=And, _, _)) {
        if fpred is Lit(Bool(true)) {
          return pushdown_predicates_fast(
            input, incoming_preds, max_cid, already_folded,
          )
        }
        return pushdown_predicates_fast(input, [fpred], max_cid, already_folded)
      }
      let combined : Array[@plan.BExpr] = Array(
        capacity=incoming_preds.length() + 4,
      )
      for p in incoming_preds {
        combined.push(p)
      }
      @plan.split_conjuncts(fpred, combined)
      pushdown_predicates_fast(
        input,
        infer_transitive_predicates_fast(combined, max_cid),
        max_cid,
        already_folded,
      )
    }
    LJoin(left~, right~, kind~, cond~, out_cols~) => {
      let use_bits = max_cid >= 0 && max_cid < 63
      let r_schema = right.schema()
      let l_schema = left.schema()
      let l_bits = if use_bits { schema_bits(l_schema) } else { 0UL }
      let r_bits = if use_bits { schema_bits(r_schema) } else { 0UL }
      let mut eff_kind = kind
      if eff_kind == Left && !incoming_preds.is_empty() {
        let r_null_mask : FixedArray[Bool]? = if use_bits {
          None
        } else {
          Some(build_schema_mask(r_schema, max_cid))
        }
        for p in incoming_preds {
          if @verified.null_abs_is_falsy(eval_null_abs(p, r_bits, r_null_mask)) {
            eff_kind = Inner
            break
          }
        }
      }
      // Fast path for binary Inner join with a single non-And join predicate and no incoming predicates!
      if eff_kind == Inner && incoming_preds.is_empty() && use_bits {
        match cond {
          Some(c) if !(c is Binary(op=And, _, _)) => {
            let fc = if already_folded { c } else { fold_expr(c) }
            let cb = expr_col_bits(fc)
            if (cb & l_bits) != cb && (cb & r_bits) != cb {
              let new_left = pushdown_predicates_fast(
                left, incoming_preds, max_cid, already_folded,
              )
              let new_right = pushdown_predicates_fast(
                right, incoming_preds, max_cid, already_folded,
              )
              if physical_equal(new_left, left) &&
                physical_equal(new_right, right) &&
                kind == Inner &&
                physical_equal(fc, c) {
                return plan
              }
              let new_out = if kind != Left &&
                physical_equal(new_left.schema(), l_schema) &&
                physical_equal(new_right.schema(), r_schema) {
                out_cols
              } else {
                combine_join_schemas(
                  new_left.schema(),
                  new_right.schema(),
                  false,
                )
              }
              let final_cond : @plan.BExpr? = if physical_equal(fc, c) {
                cond
              } else {
                Some(fc)
              }
              return LJoin(
                left=new_left,
                right=new_right,
                kind=Inner,
                cond=final_cond,
                out_cols=new_out,
              )
            }
          }
          _ => ()
        }
      }
      let l_avail_opt : FixedArray[Bool]? = if use_bits {
        None
      } else {
        Some(build_schema_mask(l_schema, max_cid))
      }
      let r_avail_opt : FixedArray[Bool]? = if use_bits {
        None
      } else {
        Some(build_schema_mask(r_schema, max_cid))
      }
      if eff_kind == Right || eff_kind == Full {
        let new_left = pushdown_predicates_fast(
          left,
          [],
          max_cid,
          already_folded,
        )
        let new_right = pushdown_predicates_fast(
          right,
          [],
          max_cid,
          already_folded,
        )
        let new_cond : @plan.BExpr? = match cond {
          Some(c) => {
            let fc = if already_folded { c } else { fold_expr(c) }
            if physical_equal(fc, c) {
              cond
            } else {
              Some(fc)
            }
          }
          None => None
        }
        let new_out = if physical_equal(new_left.schema(), l_schema) &&
          physical_equal(new_right.schema(), r_schema) {
          out_cols
        } else {
          combine_join_schemas_kind(
            new_left.schema(),
            new_right.schema(),
            eff_kind,
          )
        }
        let jnode = if physical_equal(new_left, left) &&
          physical_equal(new_right, right) &&
          opt_bexpr_same(new_cond, cond) {
          plan
        } else {
          LJoin(
            left=new_left,
            right=new_right,
            kind=eff_kind,
            cond=new_cond,
            out_cols=new_out,
          )
        }
        if incoming_preds.is_empty() {
          jnode
        } else {
          LFilter(
            input=jnode,
            pred=@plan.combine_conjuncts(incoming_preds),
            out_cols=jnode.schema(),
          )
        }
      } else if eff_kind == Inner || eff_kind == Cross {
        let pool : Array[@plan.BExpr] = Array(
          capacity=incoming_preds.length() + 4,
        )
        for p in incoming_preds {
          pool.push(p)
        }
        match cond {
          Some(c) => {
            let fc = if already_folded { c } else { fold_expr(c) }
            @plan.split_conjuncts(fc, pool)
          }
          None => ()
        }
        let closed_pool = infer_transitive_predicates_fast(pool, max_cid)
        let left_push : Array[@plan.BExpr] = []
        let right_push : Array[@plan.BExpr] = []
        let join_conds : Array[@plan.BExpr] = []
        match (l_avail_opt, r_avail_opt) {
          (Some(lm), Some(rm)) =>
            for p in closed_pool {
              let in_l = expr_covered_by_mask(p, lm)
              let in_r = expr_covered_by_mask(p, rm)
              if in_l && !in_r {
                append_unique_pred(left_push, p)
              } else if in_r && !in_l {
                append_unique_pred(right_push, p)
              } else if in_l && in_r {
                append_unique_pred(left_push, p)
              } else {
                append_unique_pred(join_conds, p)
              }
            }
          _ =>
            for p in closed_pool {
              let pb = expr_col_bits(p)
              let in_l = (pb & l_bits) == pb
              let in_r = (pb & r_bits) == pb
              if in_l && !in_r {
                append_unique_pred(left_push, p)
              } else if in_r && !in_l {
                append_unique_pred(right_push, p)
              } else if in_l && in_r {
                append_unique_pred(left_push, p)
              } else {
                append_unique_pred(join_conds, p)
              }
            }
        }
        let new_left = pushdown_predicates_fast(
          left, left_push, max_cid, already_folded,
        )
        let new_right = pushdown_predicates_fast(
          right, right_push, max_cid, already_folded,
        )
        let final_kind : @sql.JoinKind = if !join_conds.is_empty() {
          Inner
        } else {
          eff_kind
        }
        let final_cond : @plan.BExpr? = if join_conds.is_empty() {
          None
        } else if join_conds.length() == 1 {
          match cond {
            Some(orig_c) if physical_equal(join_conds[0], orig_c) => cond
            _ => Some(join_conds[0])
          }
        } else {
          Some(@plan.combine_conjuncts(join_conds))
        }
        if physical_equal(new_left, left) &&
          physical_equal(new_right, right) &&
          final_kind == kind &&
          opt_bexpr_same(final_cond, cond) {
          return plan
        }
        let new_out = if kind != Left &&
          physical_equal(new_left.schema(), l_schema) &&
          physical_equal(new_right.schema(), r_schema) {
          out_cols
        } else {
          combine_join_schemas(new_left.schema(), new_right.schema(), false)
        }
        LJoin(
          left=new_left,
          right=new_right,
          kind=final_kind,
          cond=final_cond,
          out_cols=new_out,
        )
      } else if eff_kind == Left {
        let left_push : Array[@plan.BExpr] = []
        let post_join : Array[@plan.BExpr] = []
        match l_avail_opt {
          Some(lm) =>
            for p in incoming_preds {
              if expr_covered_by_mask(p, lm) {
                append_unique_pred(left_push, p)
              } else {
                append_unique_pred(post_join, p)
              }
            }
          None =>
            for p in incoming_preds {
              let pb = expr_col_bits(p)
              if (pb & l_bits) == pb {
                append_unique_pred(left_push, p)
              } else {
                append_unique_pred(post_join, p)
              }
            }
        }
        let right_push : Array[@plan.BExpr] = []
        let on_keep : Array[@plan.BExpr] = []
        match cond {
          Some(c) => {
            let fc = if already_folded { c } else { fold_expr(c) }
            let on_parts : Array[@plan.BExpr] = []
            @plan.split_conjuncts(fc, on_parts)
            match (l_avail_opt, r_avail_opt) {
              (Some(lm), Some(rm)) =>
                for p in on_parts {
                  let in_r = expr_covered_by_mask(p, rm)
                  let in_l = expr_covered_by_mask(p, lm)
                  if in_r && !in_l {
                    append_unique_pred(right_push, p)
                  } else {
                    append_unique_pred(on_keep, p)
                  }
                }
              _ =>
                for p in on_parts {
                  let pb = expr_col_bits(p)
                  let in_r = (pb & r_bits) == pb
                  let in_l = (pb & l_bits) == pb
                  if in_r && !in_l {
                    append_unique_pred(right_push, p)
                  } else {
                    append_unique_pred(on_keep, p)
                  }
                }
            }
          }
          None => ()
        }
        let new_left = pushdown_predicates_fast(
          left, left_push, max_cid, already_folded,
        )
        let new_right = pushdown_predicates_fast(
          right, right_push, max_cid, already_folded,
        )
        let new_cond : @plan.BExpr? = if on_keep.is_empty() {
          None
        } else if on_keep.length() == 1 {
          match cond {
            Some(orig_c) if physical_equal(on_keep[0], orig_c) => cond
            _ => Some(on_keep[0])
          }
        } else {
          Some(@plan.combine_conjuncts(on_keep))
        }
        let jnode = if physical_equal(new_left, left) &&
          physical_equal(new_right, right) &&
          opt_bexpr_same(new_cond, cond) {
          plan
        } else {
          let new_out = if physical_equal(new_left.schema(), l_schema) &&
            physical_equal(new_right.schema(), r_schema) {
            out_cols
          } else {
            combine_join_schemas(new_left.schema(), new_right.schema(), true)
          }
          @plan.LogicalPlan::LJoin(
            left=new_left,
            right=new_right,
            kind=Left,
            cond=new_cond,
            out_cols=new_out,
          )
        }
        if post_join.is_empty() {
          jnode
        } else {
          LFilter(
            input=jnode,
            pred=@plan.combine_conjuncts(post_join),
            out_cols=jnode.schema(),
          )
        }
      } else {
        let left_push : Array[@plan.BExpr] = []
        for p in incoming_preds {
          append_unique_pred(left_push, p)
        }
        let right_push : Array[@plan.BExpr] = []
        let on_keep : Array[@plan.BExpr] = []
        let on_raw : Array[@plan.BExpr] = []
        match cond {
          Some(c) => {
            let fc = if already_folded { c } else { fold_expr(c) }
            @plan.split_conjuncts(fc, on_raw)
          }
          None => ()
        }
        let combined_for_trans : Array[@plan.BExpr] = Array(
          capacity=left_push.length() + on_raw.length(),
        )
        for lp in left_push {
          combined_for_trans.push(lp)
        }
        for op in on_raw {
          combined_for_trans.push(op)
        }
        let inferred_all = infer_transitive_predicates_fast(
          combined_for_trans, max_cid,
        )
        match (l_avail_opt, r_avail_opt) {
          (Some(lm), Some(rm)) => {
            for p in inferred_all {
              let in_l = expr_covered_by_mask(p, lm)
              let in_r = expr_covered_by_mask(p, rm)
              if in_r && !in_l {
                append_unique_pred(right_push, p)
              } else if eff_kind == Semi && in_l && !in_r {
                append_unique_pred(left_push, p)
              }
            }
            for op in on_raw {
              let in_l = expr_covered_by_mask(op, lm)
              let in_r = expr_covered_by_mask(op, rm)
              if in_r && !in_l {
                append_unique_pred(right_push, op)
              } else if eff_kind == Semi && in_l && !in_r {
                append_unique_pred(left_push, op)
              } else {
                append_unique_pred(on_keep, op)
              }
            }
          }
          _ => {
            for p in inferred_all {
              let pb = expr_col_bits(p)
              let in_l = (pb & l_bits) == pb
              let in_r = (pb & r_bits) == pb
              if in_r && !in_l {
                append_unique_pred(right_push, p)
              } else if eff_kind == Semi && in_l && !in_r {
                append_unique_pred(left_push, p)
              }
            }
            for op in on_raw {
              let pb = expr_col_bits(op)
              let in_l = (pb & l_bits) == pb
              let in_r = (pb & r_bits) == pb
              if in_r && !in_l {
                append_unique_pred(right_push, op)
              } else if eff_kind == Semi && in_l && !in_r {
                append_unique_pred(left_push, op)
              } else {
                append_unique_pred(on_keep, op)
              }
            }
          }
        }
        let new_left = pushdown_predicates_fast(
          left, left_push, max_cid, already_folded,
        )
        let new_right = pushdown_predicates_fast(
          right, right_push, max_cid, already_folded,
        )
        let new_cond : @plan.BExpr? = if on_keep.is_empty() {
          None
        } else if on_keep.length() == 1 {
          match cond {
            Some(orig_c) if physical_equal(on_keep[0], orig_c) => cond
            _ => Some(on_keep[0])
          }
        } else {
          Some(@plan.combine_conjuncts(on_keep))
        }
        if physical_equal(new_left, left) &&
          physical_equal(new_right, right) &&
          opt_bexpr_same(new_cond, cond) {
          plan
        } else {
          LJoin(
            left=new_left,
            right=new_right,
            kind=eff_kind,
            cond=new_cond,
            out_cols=new_left.schema(),
          )
        }
      }
    }
    LProject(input~, exprs~, out_cols~) => {
      if incoming_preds.is_empty() {
        let new_in = pushdown_predicates_fast(
          input, incoming_preds, max_cid, already_folded,
        )
        if physical_equal(new_in, input) {
          return plan
        }
        return LProject(input=new_in, exprs~, out_cols~)
      }
      let pushed_below : Array[@plan.BExpr] = Array(
        capacity=incoming_preds.length(),
      )
      let mut kept_above_opt : Array[@plan.BExpr]? = None
      for p in incoming_preds {
        if @plan.contains_subquery(p) {
          let ka = match kept_above_opt {
            Some(a) => a
            None => {
              let na : Array[@plan.BExpr] = []
              kept_above_opt = Some(na)
              na
            }
          }
          ka.push(p)
        } else {
          let sub_p = subst_col_pairs(p, exprs)
          pushed_below.push(
            if already_folded && physical_equal(sub_p, p) {
              p
            } else {
              fold_expr(sub_p)
            },
          )
        }
      }
      let new_in = pushdown_predicates_fast(
        input, pushed_below, max_cid, already_folded,
      )
      let proj_node = if physical_equal(new_in, input) {
        plan
      } else {
        @plan.LogicalPlan::LProject(input=new_in, exprs~, out_cols~)
      }
      match kept_above_opt {
        None => proj_node
        Some(kept_above) =>
          LFilter(
            input=proj_node,
            pred=@plan.combine_conjuncts(kept_above),
            out_cols~,
          )
      }
    }
    LAggregate(input~, group_keys~, aggs~, out_cols~) => {
      if incoming_preds.is_empty() {
        let new_in = pushdown_predicates_fast(
          input, incoming_preds, max_cid, already_folded,
        )
        if physical_equal(new_in, input) {
          return plan
        }
        return LAggregate(input=new_in, group_keys~, aggs~, out_cols~)
      }
      let push_below : Array[@plan.BExpr] = []
      let keep_having : Array[@plan.BExpr] = []
      if group_keys.is_empty() {
        for p in incoming_preds {
          keep_having.push(p)
        }
      } else if max_cid >= 0 && max_cid < 63 {
        let mut gk_bits = 0UL
        for gk in group_keys {
          let id = gk.0.id
          if id >= 0 && id < 63 {
            gk_bits = gk_bits | (1UL << id)
          }
        }
        for p in incoming_preds {
          let pb = expr_col_bits(p)
          if !@plan.contains_subquery(p) && (pb & gk_bits) == pb {
            push_below.push(fold_expr(subst_col_pairs(p, group_keys)))
          } else {
            keep_having.push(p)
          }
        }
      } else {
        let gk_mask = FixedArray::make(max_cid + 1, false)
        for gk in group_keys {
          if gk.0.id >= 0 && gk.0.id <= max_cid {
            gk_mask[gk.0.id] = true
          }
        }
        for p in incoming_preds {
          if !@plan.contains_subquery(p) && expr_covered_by_mask(p, gk_mask) {
            push_below.push(fold_expr(subst_col_pairs(p, group_keys)))
          } else {
            keep_having.push(p)
          }
        }
      }
      let new_in = pushdown_predicates_fast(
        input, push_below, max_cid, already_folded,
      )
      let agg_node = if physical_equal(new_in, input) {
        plan
      } else {
        @plan.LogicalPlan::LAggregate(
          input=new_in,
          group_keys~,
          aggs~,
          out_cols~,
        )
      }
      if keep_having.is_empty() {
        agg_node
      } else {
        LFilter(
          input=agg_node,
          pred=@plan.combine_conjuncts(keep_having),
          out_cols~,
        )
      }
    }
    LSort(input~, items~, ..) => {
      let new_in = pushdown_predicates_fast(
        input, incoming_preds, max_cid, already_folded,
      )
      if physical_equal(new_in, input) {
        plan
      } else {
        LSort(input=new_in, items~, out_cols=new_in.schema())
      }
    }
    LWindow(input~, specs~, out_cols~) => {
      let empty_preds : Array[@plan.BExpr] = []
      let new_in = pushdown_predicates_fast(
        input, empty_preds, max_cid, already_folded,
      )
      let win_node = if physical_equal(new_in, input) {
        plan
      } else {
        LWindow(input=new_in, specs~, out_cols~)
      }
      if incoming_preds.is_empty() {
        win_node
      } else {
        LFilter(
          input=win_node,
          pred=@plan.combine_conjuncts(incoming_preds),
          out_cols~,
        )
      }
    }
    LDistinct(input~, ..) => {
      let new_in = pushdown_predicates_fast(
        input, incoming_preds, max_cid, already_folded,
      )
      if physical_equal(new_in, input) {
        plan
      } else {
        LDistinct(input=new_in, out_cols=new_in.schema())
      }
    }
    LLimit(input~, limit~, offset~, out_cols~) => {
      let empty_preds : Array[@plan.BExpr] = if incoming_preds.is_empty() {
        incoming_preds
      } else {
        []
      }
      let new_in = pushdown_predicates_fast(
        input, empty_preds, max_cid, already_folded,
      )
      let lim_node = if physical_equal(new_in, input) {
        plan
      } else {
        @plan.LogicalPlan::LLimit(input=new_in, limit~, offset~, out_cols~)
      }
      if incoming_preds.is_empty() {
        lim_node
      } else {
        LFilter(
          input=lim_node,
          pred=@plan.combine_conjuncts(incoming_preds),
          out_cols~,
        )
      }
    }
    LSetOp(first~, ops~, out_cols~) => {
      let empty_preds : Array[@plan.BExpr] = []
      let nf = pushdown_predicates_fast(
        first, empty_preds, max_cid, already_folded,
      )
      let nops : Array[(@sql.SetOpKind, @plan.LogicalPlan)] = []
      let mut changed = !physical_equal(nf, first)
      for pair in ops {
        let nb = pushdown_predicates_fast(
          pair.1,
          empty_preds,
          max_cid,
          already_folded,
        )
        if !physical_equal(nb, pair.1) {
          changed = true
        }
        nops.push((pair.0, nb))
      }
      let node = if changed {
        @plan.LogicalPlan::LSetOp(first=nf, ops=nops, out_cols~)
      } else {
        plan
      }
      if incoming_preds.is_empty() {
        node
      } else {
        LFilter(
          input=node,
          pred=@plan.combine_conjuncts(incoming_preds),
          out_cols=node.schema(),
        )
      }
    }
  }
}

///|
/// Register-passed `UInt64` bitmask top-down column pruner (`max_cid < 63` — zero `FixedArray` allocs!).
fn prune_columns_bits(
  plan : @plan.LogicalPlan,
  req_bits : UInt64,
) -> @plan.LogicalPlan {
  match plan {
    LSingleRow(..) => plan
    LScan(rel_id~, table_name~, table_alias~, pushed_preds~, out_cols~) => {
      let mut req = req_bits
      for p in pushed_preds {
        req = req | expr_col_bits(p)
      }
      let mut kept_cnt = 0
      for c in out_cols {
        let id = c.col_id.id
        if id >= 0 && id < 63 && ((req >> id) & 1UL) != 0UL {
          kept_cnt += 1
        }
      }
      if kept_cnt == out_cols.length() {
        return plan
      }
      let pruned : Array[@plan.ColMeta] = Array(capacity=kept_cnt)
      for c in out_cols {
        let id = c.col_id.id
        if id >= 0 && id < 63 && ((req >> id) & 1UL) != 0UL {
          pruned.push(c)
        }
      }
      LScan(rel_id~, table_name~, table_alias~, pushed_preds~, out_cols=pruned)
    }
    LFilter(input~, pred~, ..) => {
      let req = req_bits | expr_col_bits(pred)
      let new_in = prune_columns_bits(input, req)
      if physical_equal(new_in, input) {
        plan
      } else {
        LFilter(input=new_in, pred~, out_cols=new_in.schema())
      }
    }
    LProject(input~, exprs~, out_cols~) => {
      let n = exprs.length()
      let mut kept_cnt = 0
      let mut child_req = 0UL
      for i in 0..<n {
        let id = exprs[i].0.id
        if id >= 0 && id < 63 && ((req_bits >> id) & 1UL) != 0UL {
          kept_cnt += 1
          child_req = child_req | expr_col_bits(exprs[i].1)
        }
      }
      let new_in = prune_columns_bits(input, child_req)
      if kept_cnt == n {
        if physical_equal(new_in, input) {
          return plan
        }
        return LProject(input=new_in, exprs~, out_cols~)
      }
      let kept_exprs : Array[(@plan.ColId, @plan.BExpr)] = Array(
        capacity=kept_cnt,
      )
      let kept_cols : Array[@plan.ColMeta] = Array(capacity=kept_cnt)
      for i in 0..<n {
        let id = exprs[i].0.id
        if id >= 0 && id < 63 && ((req_bits >> id) & 1UL) != 0UL {
          kept_exprs.push(exprs[i])
          kept_cols.push(out_cols[i])
        }
      }
      LProject(input=new_in, exprs=kept_exprs, out_cols=kept_cols)
    }
    LJoin(left~, right~, kind~, cond~, out_cols~) => {
      let req = match cond {
        Some(c) => req_bits | expr_col_bits(c)
        None => req_bits
      }
      let new_left = prune_columns_bits(left, req)
      let new_right = prune_columns_bits(right, req)
      if physical_equal(new_left, left) && physical_equal(new_right, right) {
        return plan
      }
      let new_out : Array[@plan.ColMeta] = if kind == Semi || kind == Anti {
        new_left.schema()
      } else if physical_equal(new_left.schema(), left.schema()) &&
        physical_equal(new_right.schema(), right.schema()) {
        out_cols
      } else {
        combine_join_schemas_kind(new_left.schema(), new_right.schema(), kind)
      }
      LJoin(left=new_left, right=new_right, kind~, cond~, out_cols=new_out)
    }
    LAggregate(input~, group_keys~, aggs~, out_cols~) => {
      let mut child_req = 0UL
      for gk in group_keys {
        child_req = child_req | expr_col_bits(gk.1)
      }
      for ag in aggs {
        match ag.arg {
          Some(a) => child_req = child_req | expr_col_bits(a)
          None => ()
        }
      }
      let new_in = prune_columns_bits(input, child_req)
      if physical_equal(new_in, input) {
        plan
      } else {
        LAggregate(input=new_in, group_keys~, aggs~, out_cols~)
      }
    }
    LSort(input~, items~, ..) => {
      let mut req = req_bits
      for it in items {
        req = req | expr_col_bits(it.expr)
      }
      let new_in = prune_columns_bits(input, req)
      if physical_equal(new_in, input) {
        plan
      } else {
        LSort(input=new_in, items~, out_cols=new_in.schema())
      }
    }
    LWindow(input~, specs~, out_cols~) => {
      let mut child_req = req_bits
      for spec in specs {
        match spec.arg {
          Some(a) => child_req = child_req | expr_col_bits(a)
          None => ()
        }
        for p in spec.partition_by {
          child_req = child_req | expr_col_bits(p)
        }
        for o in spec.order_by {
          child_req = child_req | expr_col_bits(o.expr)
        }
      }
      let new_in = prune_columns_bits(input, child_req)
      if physical_equal(new_in, input) {
        plan
      } else {
        let in_len = input.schema().length()
        let new_out : Array[@plan.ColMeta] = []
        for c in new_in.schema() {
          new_out.push(c)
        }
        for i in in_len..<out_cols.length() {
          new_out.push(out_cols[i])
        }
        LWindow(input=new_in, specs~, out_cols=new_out)
      }
    }
    LDistinct(input~, out_cols~) => {
      let all_req = schema_bits(out_cols)
      let new_in = prune_columns_bits(input, all_req)
      if physical_equal(new_in, input) {
        plan
      } else {
        LDistinct(input=new_in, out_cols=new_in.schema())
      }
    }
    LLimit(input~, limit~, offset~, ..) => {
      let new_in = prune_columns_bits(input, req_bits)
      if physical_equal(new_in, input) {
        plan
      } else {
        LLimit(input=new_in, limit~, offset~, out_cols=new_in.schema())
      }
    }
    LSetOp(..) => plan
  }
}

///|
/// Fallback `FixedArray[Bool]` column pruner when `max_cid >= 63` (with structural sharing).
fn prune_columns_fast(
  plan : @plan.LogicalPlan,
  req_mask : FixedArray[Bool],
  max_cid : Int32,
) -> @plan.LogicalPlan {
  match plan {
    LSingleRow(..) => plan
    LScan(rel_id~, table_name~, table_alias~, pushed_preds~, out_cols~) => {
      for p in pushed_preds {
        mark_bexpr_cols_mask(p, req_mask)
      }
      let mut kept_cnt = 0
      for c in out_cols {
        if c.col_id.id >= 0 && c.col_id.id <= max_cid && req_mask[c.col_id.id] {
          kept_cnt += 1
        }
      }
      if kept_cnt == out_cols.length() {
        return plan
      }
      let pruned : Array[@plan.ColMeta] = Array(capacity=kept_cnt)
      for c in out_cols {
        if c.col_id.id >= 0 && c.col_id.id <= max_cid && req_mask[c.col_id.id] {
          pruned.push(c)
        }
      }
      LScan(rel_id~, table_name~, table_alias~, pushed_preds~, out_cols=pruned)
    }
    LFilter(input~, pred~, ..) => {
      mark_bexpr_cols_mask(pred, req_mask)
      let new_in = prune_columns_fast(input, req_mask, max_cid)
      if physical_equal(new_in, input) {
        plan
      } else {
        LFilter(input=new_in, pred~, out_cols=new_in.schema())
      }
    }
    LProject(input~, exprs~, out_cols~) => {
      let n = exprs.length()
      let child_req = FixedArray::make(max_cid + 1, false)
      let mut kept_cnt = 0
      for i in 0..<n {
        let cid = exprs[i].0
        if cid.id >= 0 && cid.id <= max_cid && req_mask[cid.id] {
          kept_cnt += 1
          mark_bexpr_cols_mask(exprs[i].1, child_req)
        }
      }
      let new_in = prune_columns_fast(input, child_req, max_cid)
      if kept_cnt == n {
        if physical_equal(new_in, input) {
          return plan
        }
        return LProject(input=new_in, exprs~, out_cols~)
      }
      let kept_exprs : Array[(@plan.ColId, @plan.BExpr)] = Array(
        capacity=kept_cnt,
      )
      let kept_cols : Array[@plan.ColMeta] = Array(capacity=kept_cnt)
      for i in 0..<n {
        let cid = exprs[i].0
        if cid.id >= 0 && cid.id <= max_cid && req_mask[cid.id] {
          kept_exprs.push(exprs[i])
          kept_cols.push(out_cols[i])
        }
      }
      LProject(input=new_in, exprs=kept_exprs, out_cols=kept_cols)
    }
    LJoin(left~, right~, kind~, cond~, out_cols~) => {
      match cond {
        Some(c) => mark_bexpr_cols_mask(c, req_mask)
        None => ()
      }
      let new_left = prune_columns_fast(left, req_mask, max_cid)
      let new_right = prune_columns_fast(right, req_mask, max_cid)
      if physical_equal(new_left, left) && physical_equal(new_right, right) {
        return plan
      }
      let new_out : Array[@plan.ColMeta] = if kind == Semi || kind == Anti {
        new_left.schema()
      } else if physical_equal(new_left.schema(), left.schema()) &&
        physical_equal(new_right.schema(), right.schema()) {
        out_cols
      } else {
        combine_join_schemas_kind(new_left.schema(), new_right.schema(), kind)
      }
      LJoin(left=new_left, right=new_right, kind~, cond~, out_cols=new_out)
    }
    LAggregate(input~, group_keys~, aggs~, out_cols~) => {
      let child_req = FixedArray::make(max_cid + 1, false)
      for gk in group_keys {
        mark_bexpr_cols_mask(gk.1, child_req)
      }
      for ag in aggs {
        match ag.arg {
          Some(a) => mark_bexpr_cols_mask(a, child_req)
          None => ()
        }
      }
      let new_in = prune_columns_fast(input, child_req, max_cid)
      if physical_equal(new_in, input) {
        plan
      } else {
        LAggregate(input=new_in, group_keys~, aggs~, out_cols~)
      }
    }
    LSort(input~, items~, ..) => {
      for it in items {
        mark_bexpr_cols_mask(it.expr, req_mask)
      }
      let new_in = prune_columns_fast(input, req_mask, max_cid)
      if physical_equal(new_in, input) {
        plan
      } else {
        LSort(input=new_in, items~, out_cols=new_in.schema())
      }
    }
    LWindow(input~, specs~, out_cols~) => {
      let child_req = FixedArray::make(max_cid + 1, false)
      for i in 0..<child_req.length() {
        if req_mask[i] {
          child_req[i] = true
        }
      }
      for spec in specs {
        match spec.arg {
          Some(a) => mark_bexpr_cols_mask(a, child_req)
          None => ()
        }
        for p in spec.partition_by {
          mark_bexpr_cols_mask(p, child_req)
        }
        for o in spec.order_by {
          mark_bexpr_cols_mask(o.expr, child_req)
        }
      }
      let new_in = prune_columns_fast(input, child_req, max_cid)
      if physical_equal(new_in, input) {
        plan
      } else {
        let in_len = input.schema().length()
        let new_out : Array[@plan.ColMeta] = []
        for c in new_in.schema() {
          new_out.push(c)
        }
        for i in in_len..<out_cols.length() {
          new_out.push(out_cols[i])
        }
        LWindow(input=new_in, specs~, out_cols=new_out)
      }
    }
    LDistinct(input~, out_cols~) => {
      let all_req = FixedArray::make(max_cid + 1, false)
      for c in out_cols {
        if c.col_id.id >= 0 && c.col_id.id <= max_cid {
          all_req[c.col_id.id] = true
        }
      }
      let new_in = prune_columns_fast(input, all_req, max_cid)
      if physical_equal(new_in, input) {
        plan
      } else {
        LDistinct(input=new_in, out_cols=new_in.schema())
      }
    }
    LLimit(input~, limit~, offset~, ..) => {
      let new_in = prune_columns_fast(input, req_mask, max_cid)
      if physical_equal(new_in, input) {
        plan
      } else {
        LLimit(input=new_in, limit~, offset~, out_cols=new_in.schema())
      }
    }
    LSetOp(..) => plan
  }
}

///|
fn pushdown_semi_anti_joins_fast(
  plan : @plan.LogicalPlan,
  max_cid : Int32,
) -> @plan.LogicalPlan {
  match plan {
    LSingleRow(..) | LScan(..) => plan
    LFilter(input~, pred~, ..) => {
      let c = pushdown_semi_anti_joins_fast(input, max_cid)
      if physical_equal(c, input) {
        plan
      } else {
        LFilter(input=c, pred~, out_cols=c.schema())
      }
    }
    LProject(input~, exprs~, out_cols~) => {
      let c = pushdown_semi_anti_joins_fast(input, max_cid)
      if physical_equal(c, input) {
        plan
      } else {
        LProject(input=c, exprs~, out_cols~)
      }
    }
    LAggregate(input~, group_keys~, aggs~, out_cols~) => {
      let c = pushdown_semi_anti_joins_fast(input, max_cid)
      if physical_equal(c, input) {
        plan
      } else {
        LAggregate(input=c, group_keys~, aggs~, out_cols~)
      }
    }
    LSort(input~, items~, ..) => {
      let c = pushdown_semi_anti_joins_fast(input, max_cid)
      if physical_equal(c, input) {
        plan
      } else {
        LSort(input=c, items~, out_cols=c.schema())
      }
    }
    LWindow(input~, specs~, out_cols~) => {
      let c = pushdown_semi_anti_joins_fast(input, max_cid)
      if physical_equal(c, input) {
        plan
      } else {
        LWindow(input=c, specs~, out_cols~)
      }
    }
    LDistinct(input~, ..) => {
      let c = pushdown_semi_anti_joins_fast(input, max_cid)
      if physical_equal(c, input) {
        plan
      } else {
        LDistinct(input=c, out_cols=c.schema())
      }
    }
    LLimit(input~, limit~, offset~, ..) => {
      let c = pushdown_semi_anti_joins_fast(input, max_cid)
      if physical_equal(c, input) {
        plan
      } else {
        LLimit(input=c, limit~, offset~, out_cols=c.schema())
      }
    }
    LJoin(left~, right~, kind~, cond~, out_cols~) => {
      let l = pushdown_semi_anti_joins_fast(left, max_cid)
      let r = pushdown_semi_anti_joins_fast(right, max_cid)
      if (kind == Semi || kind == Anti) && cond is Some(sc) {
        match l {
          LJoin(
            left=il,
            right=ir,
            kind=Inner
            | Cross as ikind,
            cond=icond,
            out_cols=i_out_cols,
          ) => {
            let mut push_il = false
            let mut push_ir = false
            if max_cid >= 0 && max_cid < 63 {
              let sc_bits = expr_col_bits(sc)
              let r_bits = schema_bits(r.schema())
              if (sc_bits & r_bits) != sc_bits {
                if (sc_bits & (schema_bits(il.schema()) | r_bits)) == sc_bits {
                  push_il = true
                } else if (sc_bits & (schema_bits(ir.schema()) | r_bits)) ==
                  sc_bits {
                  push_ir = true
                }
              }
            } else {
              let r_avail = build_schema_mask(r.schema(), max_cid)
              if !expr_covered_by_mask(sc, r_avail) {
                let il_plus_r = build_schema_mask(il.schema(), max_cid)
                for rc in r.schema() {
                  if rc.col_id.id >= 0 && rc.col_id.id <= max_cid {
                    il_plus_r[rc.col_id.id] = true
                  }
                }
                if expr_covered_by_mask(sc, il_plus_r) {
                  push_il = true
                } else {
                  let ir_plus_r = build_schema_mask(ir.schema(), max_cid)
                  for rc in r.schema() {
                    if rc.col_id.id >= 0 && rc.col_id.id <= max_cid {
                      ir_plus_r[rc.col_id.id] = true
                    }
                  }
                  if expr_covered_by_mask(sc, ir_plus_r) {
                    push_ir = true
                  }
                }
              }
            }
            if push_il {
              let pushed = pushdown_semi_anti_joins_fast(
                LJoin(
                  left=il,
                  right=r,
                  kind~,
                  cond=Some(sc),
                  out_cols=il.schema(),
                ),
                max_cid,
              )
              let comb = if physical_equal(pushed.schema(), il.schema()) {
                i_out_cols
              } else {
                combine_join_schemas(pushed.schema(), ir.schema(), false)
              }
              return LJoin(
                left=pushed,
                right=ir,
                kind=ikind,
                cond=icond,
                out_cols=comb,
              )
            }
            if push_ir {
              let pushed = pushdown_semi_anti_joins_fast(
                LJoin(
                  left=ir,
                  right=r,
                  kind~,
                  cond=Some(sc),
                  out_cols=ir.schema(),
                ),
                max_cid,
              )
              let comb = if physical_equal(pushed.schema(), ir.schema()) {
                i_out_cols
              } else {
                combine_join_schemas(il.schema(), pushed.schema(), false)
              }
              return LJoin(
                left=il,
                right=pushed,
                kind=ikind,
                cond=icond,
                out_cols=comb,
              )
            }
          }
          _ => ()
        }
      }
      if physical_equal(l, left) && physical_equal(r, right) {
        return plan
      }
      let new_out : Array[@plan.ColMeta] = if kind == Semi || kind == Anti {
        l.schema()
      } else if physical_equal(l.schema(), left.schema()) &&
        physical_equal(r.schema(), right.schema()) {
        out_cols
      } else {
        combine_join_schemas_kind(l.schema(), r.schema(), kind)
      }
      LJoin(left=l, right=r, kind~, cond~, out_cols=new_out)
    }
    LSetOp(first~, ops~, out_cols~) => {
      let nf = pushdown_semi_anti_joins_fast(first, max_cid)
      let nops : Array[(@sql.SetOpKind, @plan.LogicalPlan)] = []
      let mut changed = !physical_equal(nf, first)
      for pair in ops {
        let nb = pushdown_semi_anti_joins_fast(pair.1, max_cid)
        if !physical_equal(nb, pair.1) {
          changed = true
        }
        nops.push((pair.0, nb))
      }
      if changed {
        @plan.LogicalPlan::LSetOp(first=nf, ops=nops, out_cols~)
      } else {
        plan
      }
    }
  }
}

///|
/// Fast `#valtype` logical rewrite + `Semi`/`Anti` pushdown pipeline (`O7_HolisticFusion`).
pub fn rewrite_and_pushdown_fast(
  plan : @plan.LogicalPlan,
  next_col_id : Int32,
) -> @plan.LogicalPlan {
  let max_cid = if next_col_id < 0 {
    scan_max_col_id_plan(plan, 0)
  } else {
    next_col_id
  }
  let has_subq = plan_has_subquery_fast(plan)
  let p1 = if has_subq {
    fold_and_unnest_plan_core(plan, max_cid, true)
  } else {
    fold_plan_no_subquery(plan)
  }
  let p1_like = rewrite_like_prefix_plan(p1)
  let empty_preds : Array[@plan.BExpr] = []
  let p2 = pushdown_predicates_fast(p1_like, empty_preds, max_cid, true)
  let p3 = if max_cid >= 0 && max_cid < 63 {
    prune_columns_bits(p2, schema_bits(p2.schema()))
  } else {
    let req_mask = build_schema_mask(p2.schema(), max_cid)
    prune_columns_fast(p2, req_mask, max_cid)
  }
  if has_subq || plan_has_semi_anti_fast(p3) {
    pushdown_semi_anti_joins_fast(p3, max_cid)
  } else {
    p3
  }
}

///|
fn plan_has_semi_anti_fast(plan : @plan.LogicalPlan) -> Bool {
  match plan {
    LSingleRow(..) | LScan(..) => false
    LFilter(input~, ..)
    | LProject(input~, ..)
    | LAggregate(input~, ..)
    | LSort(input~, ..)
    | LWindow(input~, ..)
    | LDistinct(input~, ..)
    | LLimit(input~, ..) => plan_has_semi_anti_fast(input)
    LJoin(left~, right~, kind~, ..) =>
      kind == Semi ||
      kind == Anti ||
      plan_has_semi_anti_fast(left) ||
      plan_has_semi_anti_fast(right)
    LSetOp(first~, ops~, ..) => {
      if plan_has_semi_anti_fast(first) {
        return true
      }
      for pair in ops {
        if plan_has_semi_anti_fast(pair.1) {
          return true
        }
      }
      false
    }
  }
}

///|
/// Infer transitive single-column filters across `Col(a) = Col(b)` equivalence classes.
pub fn infer_transitive_predicates(
  conjuncts : Array[@plan.BExpr],
) -> Array[@plan.BExpr] {
  let mut max_cid = 0
  for c in conjuncts {
    max_cid = scan_max_col_id_expr(c, max_cid)
  }
  let res = infer_transitive_predicates_fast(conjuncts, max_cid)
  if physical_equal(res, conjuncts) {
    conjuncts.copy()
  } else {
    res
  }
}

///|
/// Push predicates down through logical operators (including outer-to-inner
/// null-rejection promotion and Cross->Inner promotion), and into `LScan.pushed_preds`.
pub fn pushdown_predicates(
  plan : @plan.LogicalPlan,
  incoming_preds : Array[@plan.BExpr],
) -> @plan.LogicalPlan {
  let mut max_cid = scan_max_col_id_plan(plan, 0)
  for p in incoming_preds {
    max_cid = scan_max_col_id_expr(p, max_cid)
  }
  pushdown_predicates_fast(plan, incoming_preds, max_cid, false)
}

///|
/// Pass 3: Top-down dead-column projection pruning so base `LScan`s and `LJoin`s
/// only materialize columns actually referenced upstream!
pub fn prune_columns(
  plan : @plan.LogicalPlan,
  required : Map[@plan.ColId, Bool],
) -> @plan.LogicalPlan {
  let mut max_cid = scan_max_col_id_plan(plan, 0)
  for cid, v in required {
    if v && cid.id > max_cid {
      max_cid = cid.id
    }
  }
  if max_cid >= 0 && max_cid < 63 {
    let mut req_bits = 0UL
    for cid, v in required {
      if v && cid.id >= 0 && cid.id < 63 {
        req_bits = req_bits | (1UL << cid.id)
      }
    }
    prune_columns_bits(plan, req_bits)
  } else {
    let req_mask = FixedArray::make(max_cid + 1, false)
    for cid, v in required {
      if v && cid.id >= 0 && cid.id <= max_cid {
        req_mask[cid.id] = true
      }
    }
    prune_columns_fast(plan, req_mask, max_cid)
  }
}

///|
/// Full logical rewrite pipeline (backed by zero-`Map` `UInt64` bitmask / `FixedArray[Bool]` passes):
/// `fold_and_unnest_plan_core` (or `fold_plan_no_subquery`) -> `pushdown_predicates_fast` -> `prune_columns_bits`.
pub fn rewrite_logical(plan : @plan.LogicalPlan) -> @plan.LogicalPlan {
  let max_cid = scan_max_col_id_plan(plan, 0)
  let has_subq = plan_has_subquery_fast(plan)
  let p1 = if has_subq {
    fold_and_unnest_plan_core(plan, max_cid, true)
  } else {
    fold_plan_no_subquery(plan)
  }
  let p1_like = rewrite_like_prefix_plan(p1)
  let empty_preds : Array[@plan.BExpr] = []
  let p2 = pushdown_predicates_fast(p1_like, empty_preds, max_cid, true)
  if max_cid >= 0 && max_cid < 63 {
    prune_columns_bits(p2, schema_bits(p2.schema()))
  } else {
    let req_mask = build_schema_mask(p2.schema(), max_cid)
    prune_columns_fast(p2, req_mask, max_cid)
  }
}

///|
fn schema_col_set(schema : Array[@plan.ColMeta]) -> Map[@plan.ColId, Bool] {
  let m : Map[@plan.ColId, Bool] = Map([])
  for c in schema {
    m[c.col_id] = true
  }
  m
}

///|
fn expr_covered_by(expr : @plan.BExpr, avail : Map[@plan.ColId, Bool]) -> Bool {
  let cols : Map[@plan.ColId, Bool] = Map([])
  @plan.collect_col_ids(expr, cols)
  for k, _ in cols {
    if !avail.contains(k) {
      return false
    }
  }
  let outer_cols : Map[@plan.ColId, Bool] = Map([])
  @plan.collect_outer_cols_in_expr(expr, outer_cols)
  for k, _ in outer_cols {
    if !avail.contains(k) {
      return false
    }
  }
  true
}
