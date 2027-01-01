///|
/// Bound logical expressions (`ColId`-addressed) and slot-compiled physical expressions.

///|
/// Globally unique attribute identifier within a query optimization context.
/// Marked `#valtype` so `ColId` carries zero heap boxing overhead.
#valtype
#derive(@debug.Debug, Eq, Compare, Hash)
pub(all) struct ColId {
  id : Int32
}

///|
/// Bitmask over up to 64 relation instances in a query (`1UL << rel_id`).
/// Marked `#valtype` for zero-allocation subset/hypergraph operations.
#valtype
#derive(@debug.Debug, Eq, Compare, Hash)
pub(all) struct RelSet {
  bits : UInt64
}

///|
pub fn RelSet::empty() -> RelSet {
  { bits: 0UL, }
}

///|
pub fn RelSet::singleton(rel_id : Int32) -> RelSet {
  if rel_id >= 0 && rel_id < 64 {
    { bits: 1UL << rel_id, }
  } else {
    { bits: 0UL, }
  }
}

///|
pub fn RelSet::union(self : RelSet, other : RelSet) -> RelSet {
  { bits: self.bits | other.bits, }
}

///|
pub fn RelSet::inter(self : RelSet, other : RelSet) -> RelSet {
  { bits: self.bits & other.bits, }
}

///|
pub fn RelSet::diff(self : RelSet, other : RelSet) -> RelSet {
  { bits: self.bits & self.bits.lxor(self.bits & other.bits), }
}

///|
pub fn RelSet::is_empty(self : RelSet) -> Bool {
  self.bits == 0UL
}

///|
pub fn RelSet::is_subset_of(self : RelSet, superset : RelSet) -> Bool {
  (self.bits & superset.bits) == self.bits
}

///|
pub fn RelSet::overlaps(self : RelSet, other : RelSet) -> Bool {
  (self.bits & other.bits) != 0UL
}

///|
pub fn RelSet::contains_rel(self : RelSet, rel_id : Int32) -> Bool {
  if rel_id >= 0 && rel_id < 64 {
    ((self.bits >> rel_id) & 1UL) != 0UL
  } else {
    false
  }
}

///|
pub fn RelSet::count(self : RelSet) -> Int32 {
  self.bits.popcnt()
}

///|
/// Attribute metadata attached to each `ColId` in a plan's schema.
#derive(@debug.Debug, Eq)
pub(all) struct ColMeta {
  col_id : ColId
  rel_id : Int32
  table_alias : String
  base_table : String
  base_col : String
  name : String
  col_type : @types.DataType
  nullable : Bool
}

///|
/// Bound logical expression (immune to join-order positional shifts).
#derive(@debug.Debug)
pub(all) enum BExpr {
  Lit(@types.Value)
  Col(ColId)
  OuterCol(ColId)
  Unary(op~ : @sql.UnaryOp, BExpr)
  Binary(op~ : @sql.BinOp, BExpr, BExpr)
  InList(expr~ : BExpr, negated~ : Bool, list~ : Array[BExpr])
  CaseWhen(branches~ : Array[(BExpr, BExpr)], else_expr~ : BExpr?)
  Coalesce(Array[BExpr])
  ExistsSubq(negated~ : Bool, subquery~ : LogicalPlan)
  InSubq(expr~ : BExpr, negated~ : Bool, subquery~ : LogicalPlan)
}

///|
/// Bound aggregate function specification.
#derive(@debug.Debug)
pub(all) struct AggSpec {
  out_col : ColId
  func : @sql.AggFunc
  distinct : Bool
  arg : BExpr?
  out_type : @types.DataType
}

///|
/// Logical sort key specification.
#valtype
#derive(@debug.Debug, Eq, Hash)
pub(all) struct SortKey {
  col_id : ColId
  asc : Bool
}

///|
/// Logical sort expression (before projecting sort keys to `ColId`s if needed).
#derive(@debug.Debug)
pub(all) struct BoundSortItem {
  expr : BExpr
  asc : Bool
}

///|
/// Bound window function specification over logical expressions.
#derive(@debug.Debug)
pub(all) struct WindowSpec {
  out_col : ColId
  func : @sql.WindowFunc
  arg : BExpr?
  partition_by : Array[BExpr]
  order_by : Array[BoundSortItem]
  frame : @sql.WindowFrame?
}

///|
/// Physical window function specification over compiled tuple slots.
#valtype
#derive(@debug.Debug)
pub(all) struct PWindowSpec {
  func : @sql.WindowFunc
  arg : PExpr?
  partition_by : Array[PExpr]
  order_by : Array[PSortItem]
  frame : @sql.WindowFrame?
}

///|
/// Slot-compiled physical expression for fast zero-map-lookup tuple evaluation.
#derive(@debug.Debug)
pub(all) enum PExpr {
  PLit(@types.Value)
  PSlot(Int32)
  POuter(ColId)
  PUnary(op~ : @sql.UnaryOp, PExpr)
  PBinary(op~ : @sql.BinOp, PExpr, PExpr)
  PInList(expr~ : PExpr, negated~ : Bool, list~ : Array[PExpr])
  PCaseWhen(branches~ : Array[(PExpr, PExpr)], else_expr~ : PExpr?)
  PCoalesce(Array[PExpr])
  PExistsSubq(
    negated~ : Bool,
    outer_bindings~ : Array[(ColId, Int32)],
    subplan~ : PhysicalPlan,
  )
  PInSubq(
    expr~ : PExpr,
    negated~ : Bool,
    outer_bindings~ : Array[(ColId, Int32)],
    subplan~ : PhysicalPlan,
  )
}

///|
/// Physical aggregate specification over compiled tuple slots.
#valtype
#derive(@debug.Debug)
pub(all) struct PAggSpec {
  func : @sql.AggFunc
  distinct : Bool
  arg : PExpr?
}

///|
/// Physical sort item over compiled tuple expressions.
#valtype
#derive(@debug.Debug)
pub(all) struct PSortItem {
  expr : PExpr
  asc : Bool
}

///|
/// Structural equality on `BExpr` (for CSE, group-by matching, and transitive closure).
pub fn bexpr_eq(a : BExpr, b : BExpr) -> Bool {
  match (a, b) {
    (Lit(va), Lit(vb)) =>
      match (va, vb) {
        (Float(x), Float(y)) =>
          if x.is_nan() && y.is_nan() {
            true
          } else if x.is_nan() || y.is_nan() {
            false
          } else {
            x == y
          }
        _ => va.data_type() == vb.data_type() && @types.exact_key_equiv(va, vb)
      }
    (Col(ca), Col(cb)) => ca == cb
    (OuterCol(ca), OuterCol(cb)) => ca == cb
    (Unary(op=oa, ea), Unary(op=ob, eb)) => oa == ob && bexpr_eq(ea, eb)
    (Binary(op=oa, la, ra), Binary(op=ob, lb, rb)) =>
      oa == ob && bexpr_eq(la, lb) && bexpr_eq(ra, rb)
    (InList(expr=ea, negated=na, list=la), InList(expr=eb, negated=nb, list=lb)) => {
      if na != nb || la.length() != lb.length() || !bexpr_eq(ea, eb) {
        return false
      }
      for i in 0..<la.length() {
        if !bexpr_eq(la[i], lb[i]) {
          return false
        }
      }
      true
    }
    (Coalesce(aa), Coalesce(ab)) => {
      if aa.length() != ab.length() {
        return false
      }
      for i in 0..<aa.length() {
        if !bexpr_eq(aa[i], ab[i]) {
          return false
        }
      }
      true
    }
    (CaseWhen(branches=ba, else_expr=ea), CaseWhen(branches=bb, else_expr=eb)) => {
      if ba.length() != bb.length() {
        return false
      }
      for i in 0..<ba.length() {
        if !bexpr_eq(ba[i].0, bb[i].0) || !bexpr_eq(ba[i].1, bb[i].1) {
          return false
        }
      }
      match (ea, eb) {
        (None, None) => true
        (Some(xa), Some(xb)) => bexpr_eq(xa, xb)
        _ => false
      }
    }
    _ => false
  }
}

///|
/// Collect all `ColId`s referenced directly (excluding `OuterCol`s inside subqueries).
pub fn collect_col_ids(expr : BExpr, out : Map[ColId, Bool]) -> Unit {
  match expr {
    Lit(_) | OuterCol(_) => ()
    Col(cid) => out[cid] = true
    Unary(op=_, e) => collect_col_ids(e, out)
    Binary(op=_, l, r) => {
      collect_col_ids(l, out)
      collect_col_ids(r, out)
    }
    InList(expr=e, negated=_, list~) => {
      collect_col_ids(e, out)
      for item in list {
        collect_col_ids(item, out)
      }
    }
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        collect_col_ids(b.0, out)
        collect_col_ids(b.1, out)
      }
      match else_expr {
        Some(el) => collect_col_ids(el, out)
        None => ()
      }
    }
    Coalesce(args) =>
      for a in args {
        collect_col_ids(a, out)
      }
    ExistsSubq(negated=_, subquery~) =>
      collect_outer_cols_in_plan(subquery, out)
    InSubq(expr=e, negated=_, subquery~) => {
      collect_col_ids(e, out)
      collect_outer_cols_in_plan(subquery, out)
    }
  }
}

///|
/// Collect `OuterCol` references inside a correlated subquery plan that refer to
/// the enclosing query scope.
pub fn collect_outer_cols_in_expr(expr : BExpr, out : Map[ColId, Bool]) -> Unit {
  match expr {
    OuterCol(cid) => out[cid] = true
    Lit(_) | Col(_) => ()
    Unary(op=_, e) => collect_outer_cols_in_expr(e, out)
    Binary(op=_, l, r) => {
      collect_outer_cols_in_expr(l, out)
      collect_outer_cols_in_expr(r, out)
    }
    InList(expr=e, negated=_, list~) => {
      collect_outer_cols_in_expr(e, out)
      for item in list {
        collect_outer_cols_in_expr(item, out)
      }
    }
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        collect_outer_cols_in_expr(b.0, out)
        collect_outer_cols_in_expr(b.1, out)
      }
      match else_expr {
        Some(el) => collect_outer_cols_in_expr(el, out)
        None => ()
      }
    }
    Coalesce(args) =>
      for a in args {
        collect_outer_cols_in_expr(a, out)
      }
    ExistsSubq(subquery~, ..) => collect_outer_cols_in_plan(subquery, out)
    InSubq(expr=e, subquery~, ..) => {
      collect_outer_cols_in_expr(e, out)
      collect_outer_cols_in_plan(subquery, out)
    }
  }
}

///|
pub fn collect_outer_cols_in_plan(
  plan : LogicalPlan,
  out : Map[ColId, Bool],
) -> Unit {
  match plan {
    LScan(..) | LSingleRow(..) => ()
    LFilter(input~, pred~, ..) => {
      collect_outer_cols_in_plan(input, out)
      collect_outer_cols_in_expr(pred, out)
    }
    LProject(input~, exprs~, ..) => {
      collect_outer_cols_in_plan(input, out)
      for pair in exprs {
        collect_outer_cols_in_expr(pair.1, out)
      }
    }
    LJoin(left~, right~, cond~, ..) => {
      collect_outer_cols_in_plan(left, out)
      collect_outer_cols_in_plan(right, out)
      match cond {
        Some(c) => collect_outer_cols_in_expr(c, out)
        None => ()
      }
    }
    LAggregate(input~, group_keys~, aggs~, ..) => {
      collect_outer_cols_in_plan(input, out)
      for gk in group_keys {
        collect_outer_cols_in_expr(gk.1, out)
      }
      for ag in aggs {
        match ag.arg {
          Some(a) => collect_outer_cols_in_expr(a, out)
          None => ()
        }
      }
    }
    LSort(input~, items~, ..) => {
      collect_outer_cols_in_plan(input, out)
      for it in items {
        collect_outer_cols_in_expr(it.expr, out)
      }
    }
    LWindow(input~, specs~, ..) => {
      collect_outer_cols_in_plan(input, out)
      for spec in specs {
        match spec.arg {
          Some(a) => collect_outer_cols_in_expr(a, out)
          None => ()
        }
        for p in spec.partition_by {
          collect_outer_cols_in_expr(p, out)
        }
        for it in spec.order_by {
          collect_outer_cols_in_expr(it.expr, out)
        }
      }
    }
    LDistinct(input~, ..) | LLimit(input~, ..) =>
      collect_outer_cols_in_plan(input, out)
    LSetOp(first~, ops~, ..) => {
      collect_outer_cols_in_plan(first, out)
      for pair in ops {
        collect_outer_cols_in_plan(pair.1, out)
      }
    }
  }
}

///|
/// Compute the `RelSet` of relation IDs referenced by `expr`.
pub fn expr_rel_set(expr : BExpr, col_to_rel : Map[ColId, Int32]) -> RelSet {
  let cols : Map[ColId, Bool] = Map([])
  collect_col_ids(expr, cols)
  let mut rs = RelSet::empty()
  for cid, _ in cols {
    match col_to_rel.get(cid) {
      Some(rid) => rs = rs.union(RelSet::singleton(rid))
      None => ()
    }
  }
  rs
}

///|
pub fn contains_subquery(expr : BExpr) -> Bool {
  match expr {
    ExistsSubq(..) | InSubq(..) => true
    Lit(_) | Col(_) | OuterCol(_) => false
    Unary(op=_, e) => contains_subquery(e)
    Binary(op=_, l, r) => contains_subquery(l) || contains_subquery(r)
    InList(expr=e, negated=_, list~) => {
      if contains_subquery(e) {
        return true
      }
      for item in list {
        if contains_subquery(item) {
          return true
        }
      }
      false
    }
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        if contains_subquery(b.0) || contains_subquery(b.1) {
          return true
        }
      }
      match else_expr {
        Some(el) => contains_subquery(el)
        None => false
      }
    }
    Coalesce(args) => {
      for a in args {
        if contains_subquery(a) {
          return true
        }
      }
      false
    }
  }
}

///|
/// Split a conjunction `(A AND B AND C)` into flat conjuncts `[A, B, C]`.
pub fn split_conjuncts(expr : BExpr, out : Array[BExpr]) -> Unit {
  match expr {
    Binary(op=And, l, r) => {
      split_conjuncts(l, out)
      split_conjuncts(r, out)
    }
    Lit(Bool(true)) => ()
    _ => out.push(expr)
  }
}

///|
/// Rebuild a conjunction from non-trivial conjuncts (`Lit(Bool(true))` if empty).
pub fn combine_conjuncts(conjuncts : Array[BExpr]) -> BExpr {
  if conjuncts.length() == 0 {
    return Lit(Bool(true))
  }
  let mut acc = conjuncts[0]
  for i in 1..<conjuncts.length() {
    acc = Binary(op=And, acc, conjuncts[i])
  }
  acc
}

///|
pub fn BExpr::format(self : BExpr, col_names : Map[ColId, String]) -> String {
  let lookup = fn(cid : ColId) -> String {
    match col_names.get(cid) {
      Some(s) => s
      None => "#" + cid.id.to_string()
    }
  }
  match self {
    Lit(v) => v.format()
    Col(cid) => lookup(cid)
    OuterCol(cid) => "outer(" + lookup(cid) + ")"
    Unary(op=Neg, e) => "-" + e.format(col_names)
    Unary(op=Not, e) => "NOT(" + e.format(col_names) + ")"
    Unary(op=IsNull, e) => e.format(col_names) + " IS NULL"
    Unary(op=IsNotNull, e) => e.format(col_names) + " IS NOT NULL"
    Binary(op~, l, r) =>
      "(" +
      l.format(col_names) +
      " " +
      op.symbol() +
      " " +
      r.format(col_names) +
      ")"
    InList(expr~, negated~, list~) => {
      let sb = StringBuilder()
      sb.write_string(expr.format(col_names))
      sb.write_string(if negated { " NOT IN (" } else { " IN (" })
      for i in 0..<list.length() {
        if i > 0 {
          sb.write_string(", ")
        }
        sb.write_string(list[i].format(col_names))
      }
      sb.write_string(")")
      sb.to_string()
    }
    CaseWhen(branches~, else_expr~) => {
      let sb = StringBuilder()
      sb.write_string("CASE")
      for b in branches {
        sb.write_string(" WHEN ")
        sb.write_string(b.0.format(col_names))
        sb.write_string(" THEN ")
        sb.write_string(b.1.format(col_names))
      }
      match else_expr {
        Some(el) => {
          sb.write_string(" ELSE ")
          sb.write_string(el.format(col_names))
        }
        None => ()
      }
      sb.write_string(" END")
      sb.to_string()
    }
    Coalesce(args) => {
      let sb = StringBuilder()
      sb.write_string("COALESCE(")
      for i in 0..<args.length() {
        if i > 0 {
          sb.write_string(", ")
        }
        sb.write_string(args[i].format(col_names))
      }
      sb.write_string(")")
      sb.to_string()
    }
    ExistsSubq(negated~, ..) =>
      if negated {
        "NOT EXISTS(subq)"
      } else {
        "EXISTS(subq)"
      }
    InSubq(expr~, negated~, ..) =>
      expr.format(col_names) +
      (if negated { " NOT IN (subq)" } else { " IN (subq)" })
  }
}

///|
/// SQL `LIKE` pattern matcher supporting `%` (0+ chars) and `_` (1 char).
pub fn match_like(text : String, pattern : String) -> Bool {
  let s = text.to_array()
  let p = pattern.to_array()
  let sn = s.length()
  let pn = p.length()
  let mut si = 0
  let mut pi = 0
  let mut star_pi = -1
  let mut match_si = 0
  while si < sn {
    if pi < pn && p[pi] == '%' {
      star_pi = pi
      match_si = si
      pi += 1
    } else if pi < pn && (p[pi] == '_' || p[pi] == s[si]) {
      si += 1
      pi += 1
    } else if star_pi >= 0 {
      pi = star_pi + 1
      match_si += 1
      si = match_si
    } else {
      return false
    }
  }
  while pi < pn && p[pi] == '%' {
    pi += 1
  }
  pi == pn
}

///|
pub fn value_to_tribool(v : @types.Value) -> @types.TriBool {
  match v {
    Bool(true) => True
    Bool(false) => False
    Null => Unknown
    _ => False
  }
}

///|
pub fn tribool_to_value(tb : @types.TriBool) -> @types.Value {
  match tb {
    True => Bool(true)
    False => Bool(false)
    Unknown => Null
  }
}

///|
/// Evaluate a binary SQL operator on concrete values with division-by-zero and `INT32_MIN / -1` guards.
pub fn eval_binary_values(
  op : @sql.BinOp,
  lv : @types.Value,
  rv : @types.Value,
) -> @types.Value raise @types.SqlOptError {
  if lv is Null || rv is Null {
    return Null
  }
  match op {
    Add =>
      match (lv, rv) {
        (Int(a), Int(b)) => Int(a + b)
        (Int(a), Float(b)) => Float(a.to_double() + b)
        (Float(a), Int(b)) => Float(a + b.to_double())
        (Float(a), Float(b)) => Float(a + b)
        _ => raise @types.ExecError("Operator '+' requires numeric operands")
      }
    Sub =>
      match (lv, rv) {
        (Int(a), Int(b)) => Int(a - b)
        (Int(a), Float(b)) => Float(a.to_double() - b)
        (Float(a), Int(b)) => Float(a - b.to_double())
        (Float(a), Float(b)) => Float(a - b)
        _ => raise @types.ExecError("Operator '-' requires numeric operands")
      }
    Mul =>
      match (lv, rv) {
        (Int(a), Int(b)) => Int(a * b)
        (Int(a), Float(b)) => Float(a.to_double() * b)
        (Float(a), Int(b)) => Float(a * b.to_double())
        (Float(a), Float(b)) => Float(a * b)
        _ => raise @types.ExecError("Operator '*' requires numeric operands")
      }
    Div =>
      match (lv, rv) {
        (Int(a), Int(b)) => {
          if b == 0 {
            raise @types.ExecError("Division by zero")
          }
          if a == -2147483647 - 1 && b == -1 {
            raise @types.ExecError("Integer division overflow")
          }
          Int(a / b)
        }
        (Int(a), Float(b)) => {
          if b == 0.0 {
            raise @types.ExecError("Division by zero")
          }
          Float(a.to_double() / b)
        }
        (Float(a), Int(b)) => {
          if b == 0 {
            raise @types.ExecError("Division by zero")
          }
          Float(a / b.to_double())
        }
        (Float(a), Float(b)) => {
          if b == 0.0 {
            raise @types.ExecError("Division by zero")
          }
          Float(a / b)
        }
        _ => raise @types.ExecError("Operator '/' requires numeric operands")
      }
    Mod =>
      match (lv, rv) {
        (Int(a), Int(b)) => {
          if b == 0 {
            raise @types.ExecError("Modulo by zero")
          }
          if a == -2147483647 - 1 && b == -1 {
            raise @types.ExecError("Integer modulo overflow")
          }
          Int(a % b)
        }
        _ => raise @types.ExecError("Operator '%' requires integer operands")
      }
    Eq => tribool_to_value(@types.sql_eq(lv, rv))
    Ne => tribool_to_value(@types.sql_eq(lv, rv).not())
    Lt =>
      match @types.sql_compare(lv, rv) {
        Some(c) => Bool(c < 0)
        None => Null
      }
    Le =>
      match @types.sql_compare(lv, rv) {
        Some(c) => Bool(c <= 0)
        None => Null
      }
    Gt =>
      match @types.sql_compare(lv, rv) {
        Some(c) => Bool(c > 0)
        None => Null
      }
    Ge =>
      match @types.sql_compare(lv, rv) {
        Some(c) => Bool(c >= 0)
        None => Null
      }
    Like =>
      match (lv, rv) {
        (Str(s), Str(pat)) => Bool(match_like(s, pat))
        _ => raise @types.ExecError("LIKE requires string operands")
      }
    And | Or => Null
  }
}
