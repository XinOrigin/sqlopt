///|
/// SQL Abstract Syntax Tree and canonical SQL pretty-printer.

///|
#derive(@debug.Debug, Eq, Hash)
pub(all) enum JoinKind {
  Inner
  Cross
  Left
  Right
  Full
  Semi
  Anti
}

///|
#derive(@debug.Debug, Eq, Hash)
pub(all) enum UnaryOp {
  Neg
  Not
  IsNull
  IsNotNull
}

///|
#derive(@debug.Debug, Eq, Hash)
pub(all) enum BinOp {
  Add
  Sub
  Mul
  Div
  Mod
  Eq
  Ne
  Lt
  Le
  Gt
  Ge
  Like
  And
  Or
}

///|
#derive(@debug.Debug, Eq, Hash)
pub(all) enum AggFunc {
  CountStar
  Count
  Sum
  Avg
  Min
  Max
}

///|
#derive(@debug.Debug, Eq, Hash)
pub(all) enum WindowFunc {
  RowNumber
  Rank
  DenseRank
  Sum
  Avg
  Count
  CountStar
}

///|
/// Offsets are relative to the ordered partition, including for DESC.
#derive(@debug.Debug, Eq)
pub(all) enum WindowBound[T] {
  UnboundedPreceding
  Preceding(T)
  CurrentRow
  Following(T)
  UnboundedFollowing
}

///|
#derive(@debug.Debug, Eq)
pub(all) enum WindowFrame {
  Rows(WindowBound[Int32], WindowBound[Int32])
  Range(WindowBound[Double], WindowBound[Double])
}

///|
fn[T : Show] WindowBound::format(self : WindowBound[T]) -> String {
  match self {
    UnboundedPreceding => "UNBOUNDED PRECEDING"
    Preceding(n) => n.to_string() + " PRECEDING"
    CurrentRow => "CURRENT ROW"
    Following(n) => n.to_string() + " FOLLOWING"
    UnboundedFollowing => "UNBOUNDED FOLLOWING"
  }
}

///|
fn WindowFrame::format(self : WindowFrame) -> String {
  match self {
    Rows(lo, hi) => "ROWS BETWEEN " + lo.format() + " AND " + hi.format()
    Range(lo, hi) => "RANGE BETWEEN " + lo.format() + " AND " + hi.format()
  }
}

///|
#derive(@debug.Debug)
pub(all) enum Expr {
  Lit(@types.Value)
  ColRef(table~ : String?, name~ : String)
  Unary(op~ : UnaryOp, Expr)
  Binary(op~ : BinOp, Expr, Expr)
  Between(expr~ : Expr, negated~ : Bool, low~ : Expr, high~ : Expr)
  InList(expr~ : Expr, negated~ : Bool, list~ : Array[Expr])
  InSubquery(expr~ : Expr, negated~ : Bool, query~ : SelectStmt)
  Exists(negated~ : Bool, query~ : SelectStmt)
  Agg(func~ : AggFunc, distinct~ : Bool, arg~ : Expr?)
  Window(
    func~ : WindowFunc,
    arg~ : Expr?,
    partition_by~ : Array[Expr],
    order_by~ : Array[OrderByItem],
    frame~ : WindowFrame?,
  )
  CaseWhen(branches~ : Array[(Expr, Expr)], else_expr~ : Expr?)
  Coalesce(Array[Expr])
}

///|
#derive(@debug.Debug)
pub(all) enum SelectItem {
  Wildcard
  TableWildcard(String)
  ExprItem(expr~ : Expr, item_alias~ : String?)
}

///|
#derive(@debug.Debug)
pub(all) enum TableRef {
  BaseTable(name~ : String, tbl_alias~ : String?)
  SubqueryTable(query~ : SelectStmt, tbl_alias~ : String)
  JoinTable(
    left~ : TableRef,
    kind~ : JoinKind,
    right~ : TableRef,
    on_cond~ : Expr?,
    using_cols~ : Array[String],
    natural~ : Bool,
  )
}

///|
#derive(@debug.Debug)
pub(all) struct OrderByItem {
  expr : Expr
  asc : Bool
}

///|
#derive(@debug.Debug, Eq, Hash)
pub(all) enum SetOpKind {
  Union
  UnionAll
  Intersect
  Except
}

///|
pub fn SetOpKind::label(self : SetOpKind) -> String {
  match self {
    Union => "UNION"
    UnionAll => "UNION ALL"
    Intersect => "INTERSECT"
    Except => "EXCEPT"
  }
}

///|
#derive(@debug.Debug)
pub(all) struct SetOpBranch {
  op : SetOpKind
  select : SelectStmt
}

///|
#derive(@debug.Debug)
pub(all) struct CteDef {
  name : String
  columns : Array[String]
  query : SelectStmt
  recursive : Bool
}

///|
#derive(@debug.Debug)
pub(all) struct SelectStmt {
  ctes : Array[CteDef]
  distinct : Bool
  projections : Array[SelectItem]
  from : Array[TableRef]
  where_clause : Expr?
  group_by : Array[Expr]
  having : Expr?
  order_by : Array[OrderByItem]
  limit : Int32?
  offset : Int32?
  set_ops : Array[SetOpBranch]
}

///|
#derive(@debug.Debug)
pub(all) enum Stmt {
  Select(SelectStmt)
  Explain(analyze~ : Bool, SelectStmt)
  CreateTable(name~ : String, columns~ : Array[@types.ColumnDef])
  CreateView(
    name~ : String,
    columns~ : Array[String],
    query~ : SelectStmt,
    query_sql~ : String,
  )
  InsertValues(
    table~ : String,
    columns~ : Array[String],
    rows~ : Array[Array[Expr]],
  )
  InsertSelect(table~ : String, columns~ : Array[String], query~ : SelectStmt)
  Analyze(table~ : String?)
}

///|
pub fn BinOp::symbol(self : BinOp) -> String {
  match self {
    Add => "+"
    Sub => "-"
    Mul => "*"
    Div => "/"
    Mod => "%"
    Eq => "="
    Ne => "!="
    Lt => "<"
    Le => "<="
    Gt => ">"
    Ge => ">="
    Like => "LIKE"
    And => "AND"
    Or => "OR"
  }
}

///|
pub fn JoinKind::label(self : JoinKind) -> String {
  match self {
    Inner => "INNER JOIN"
    Cross => "CROSS JOIN"
    Left => "LEFT JOIN"
    Right => "RIGHT JOIN"
    Full => "FULL OUTER JOIN"
    Semi => "SEMI JOIN"
    Anti => "ANTI JOIN"
  }
}

///|
pub fn AggFunc::label(self : AggFunc) -> String {
  match self {
    CountStar => "COUNT(*)"
    Count => "COUNT"
    Sum => "SUM"
    Avg => "AVG"
    Min => "MIN"
    Max => "MAX"
  }
}

///|
pub fn WindowFunc::label(self : WindowFunc) -> String {
  match self {
    RowNumber => "ROW_NUMBER"
    Rank => "RANK"
    DenseRank => "DENSE_RANK"
    Sum => "SUM"
    Avg => "AVG"
    Count => "COUNT"
    CountStar => "COUNT"
  }
}

///|
pub fn Expr::format(self : Expr) -> String {
  match self {
    Lit(Null) => "NULL"
    Lit(Bool(b)) => if b { "TRUE" } else { "FALSE" }
    Lit(Int(v)) => v.to_string()
    Lit(Float(v)) => v.to_string()
    Lit(Str(s)) => "'" + s + "'"
    ColRef(table=Some(t), name~) => t + "." + name
    ColRef(table=None, name~) => name
    Unary(op=Neg, e) => "-(" + e.format() + ")"
    Unary(op=Not, e) => "NOT (" + e.format() + ")"
    Unary(op=IsNull, e) => "(" + e.format() + " IS NULL)"
    Unary(op=IsNotNull, e) => "(" + e.format() + " IS NOT NULL)"
    Binary(op~, l, r) =>
      "(" + l.format() + " " + op.symbol() + " " + r.format() + ")"
    Between(expr~, negated~, low~, high~) =>
      "(" +
      expr.format() +
      (if negated { " NOT BETWEEN " } else { " BETWEEN " }) +
      low.format() +
      " AND " +
      high.format() +
      ")"
    InList(expr~, negated~, list~) => {
      let buf = StringBuilder()
      buf.write_string("(")
      buf.write_string(expr.format())
      buf.write_string(if negated { " NOT IN (" } else { " IN (" })
      for i in 0..<list.length() {
        if i > 0 {
          buf.write_string(", ")
        }
        buf.write_string(list[i].format())
      }
      buf.write_string("))")
      buf.to_string()
    }
    InSubquery(expr~, negated~, query=_) =>
      "(" +
      expr.format() +
      (if negated { " NOT IN (SELECT ...)" } else { " IN (SELECT ...)" }) +
      ")"
    Exists(negated~, query=_) =>
      if negated {
        "NOT EXISTS (SELECT ...)"
      } else {
        "EXISTS (SELECT ...)"
      }
    Agg(func=CountStar, distinct=_, arg=_) => "COUNT(*)"
    Agg(func~, distinct~, arg=Some(a)) =>
      func.label() +
      "(" +
      (if distinct { "DISTINCT " } else { "" }) +
      a.format() +
      ")"
    Agg(func~, distinct=_, arg=None) => func.label() + "()"
    Window(func~, arg~, partition_by~, order_by~, frame~) => {
      let buf = StringBuilder()
      buf.write_string(func.label())
      buf.write_string("(")
      match func {
        CountStar => buf.write_string("*")
        _ =>
          match arg {
            Some(a) => buf.write_string(a.format())
            None => ()
          }
      }
      buf.write_string(") OVER (")
      let mut wrote = false
      if partition_by.length() > 0 {
        buf.write_string("PARTITION BY ")
        for i in 0..<partition_by.length() {
          if i > 0 {
            buf.write_string(", ")
          }
          buf.write_string(partition_by[i].format())
        }
        wrote = true
      }
      if order_by.length() > 0 {
        if wrote {
          buf.write_string(" ")
        }
        buf.write_string("ORDER BY ")
        for i in 0..<order_by.length() {
          if i > 0 {
            buf.write_string(", ")
          }
          buf.write_string(order_by[i].expr.format())
          buf.write_string(if order_by[i].asc { " ASC" } else { " DESC" })
        }
      }
      if frame is Some(f) {
        if wrote || order_by.length() > 0 {
          buf.write_string(" ")
        }
        buf.write_string(f.format())
      }
      buf.write_string(")")
      buf.to_string()
    }
    CaseWhen(branches~, else_expr~) => {
      let buf = StringBuilder()
      buf.write_string("CASE")
      for pair in branches {
        buf.write_string(" WHEN ")
        buf.write_string(pair.0.format())
        buf.write_string(" THEN ")
        buf.write_string(pair.1.format())
      }
      match else_expr {
        Some(el) => {
          buf.write_string(" ELSE ")
          buf.write_string(el.format())
        }
        None => ()
      }
      buf.write_string(" END")
      buf.to_string()
    }
    Coalesce(args) => {
      let buf = StringBuilder()
      buf.write_string("COALESCE(")
      for i in 0..<args.length() {
        if i > 0 {
          buf.write_string(", ")
        }
        buf.write_string(args[i].format())
      }
      buf.write_string(")")
      buf.to_string()
    }
  }
}
