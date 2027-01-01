///|
/// Streaming recursive-descent SQL parser supporting SELECT, JOINs, subqueries,
/// aggregates, DDL & DML directly over `Parser`'s unboxed `TokKind` cursor.

///|
const MAX_PARSE_DEPTH : Int32 = 128

///|
fn Parser::enter_depth(self : Parser) -> Unit raise @types.SqlOptError {
  self.depth += 1
  if self.depth > MAX_PARSE_DEPTH {
    raise @types.ParseError("Expression or query nesting depth exceeded")
  }
}

///|
fn Parser::leave_depth(self : Parser) -> Unit {
  self.depth -= 1
}

///|
fn Parser::eat_comma(self : Parser) -> Bool raise @types.SqlOptError {
  if self.tok is TokComma {
    self.next_token()
    true
  } else {
    false
  }
}

///|
fn Parser::expect_lparen(self : Parser) -> Unit raise @types.SqlOptError {
  if self.tok is TokLParen {
    self.next_token()
  } else {
    raise @types.ParseError("Expected '('")
  }
}

///|
fn Parser::expect_rparen(self : Parser) -> Unit raise @types.SqlOptError {
  if self.tok is TokRParen {
    self.next_token()
  } else {
    raise @types.ParseError("Expected ')'")
  }
}

///|
fn Parser::expect_join(self : Parser) -> Unit raise @types.SqlOptError {
  if self.tok is KwJoin {
    self.next_token()
  } else {
    raise @types.ParseError("Expected keyword JOIN")
  }
}

///|
fn Parser::expect_null(self : Parser) -> Unit raise @types.SqlOptError {
  if self.tok is KwNull {
    self.next_token()
  } else {
    raise @types.ParseError("Expected keyword NULL")
  }
}

///|
fn Parser::expect_by(self : Parser) -> Unit raise @types.SqlOptError {
  if self.tok is KwBy {
    self.next_token()
  } else {
    raise @types.ParseError("Expected keyword BY")
  }
}

///|
fn Parser::expect_ident(self : Parser) -> String raise @types.SqlOptError {
  match self.tok {
    TokIdent => {
      let name = self.ident_string()
      self.next_token()
      name
    }
    // Allow non-structural type/agg keywords when used as column/alias names if unambiguous
    KwCount => {
      self.next_token()
      "count"
    }
    KwSum => {
      self.next_token()
      "sum"
    }
    KwAvg => {
      self.next_token()
      "avg"
    }
    KwMin => {
      self.next_token()
      "min"
    }
    KwMax => {
      self.next_token()
      "max"
    }
    KwText => {
      self.next_token()
      "text"
    }
    KwWith => {
      self.next_token()
      "with"
    }
    KwNatural => {
      self.next_token()
      "natural"
    }
    KwView => {
      self.next_token()
      "view"
    }
    KwRight => {
      self.next_token()
      "right"
    }
    KwFull => {
      self.next_token()
      "full"
    }
    _ => raise @types.ParseError("Expected identifier")
  }
}

///|
fn Parser::parse_opt_alias(self : Parser) -> String? raise @types.SqlOptError {
  if self.tok is KwAs {
    self.next_token()
    return Some(self.expect_ident())
  }
  if self.tok is TokIdent {
    let name = self.ident_string()
    self.next_token()
    Some(name)
  } else if self.tok is KwWith {
    self.next_token()
    Some("with")
  } else if self.tok is KwView {
    self.next_token()
    Some("view")
  } else {
    None
  }
}

///|
fn Parser::parse_stmt(self : Parser) -> Stmt raise @types.SqlOptError {
  match self.tok {
    KwExplain => {
      self.next_token()
      let analyze = if self.tok is KwAnalyze {
        self.next_token()
        true
      } else {
        false
      }
      let sel = self.parse_select()
      Explain(analyze~, sel)
    }
    KwAnalyze => {
      self.next_token()
      let tbl = if self.tok is TokIdent {
        let name = self.ident_string()
        self.next_token()
        Some(name)
      } else {
        None
      }
      Analyze(table=tbl)
    }
    KwCreate => {
      self.next_token()
      if self.tok is KwTable {
        self.next_token()
        let name = self.expect_ident()
        self.expect_lparen()
        let cols : Array[@types.ColumnDef] = Array(capacity=4)
        while true {
          let col_name = self.expect_ident()
          let col_type = self.parse_data_type()
          let mut nullable = true
          if self.tok is KwNot {
            self.next_token()
            self.expect_null()
            nullable = false
          } else if self.tok is KwNull {
            self.next_token()
            nullable = true
          }
          cols.push({ name: col_name, col_type, nullable, })
          if !self.eat_comma() {
            break
          }
        }
        self.expect_rparen()
        CreateTable(name~, columns=cols)
      } else if self.tok is KwView {
        self.next_token()
        let name = self.expect_ident()
        let columns : Array[String] = []
        if self.tok is TokLParen {
          self.next_token()
          while true {
            columns.push(self.expect_ident())
            if !self.eat_comma() {
              break
            }
          }
          self.expect_rparen()
        }
        if self.tok is KwAs {
          self.next_token()
        } else {
          raise @types.ParseError("Expected keyword AS in CREATE VIEW")
        }
        let body_start = self.tok_start
        let query = self.parse_select()
        let body_end = if self.tok is TokEof {
          self.len
        } else if self.tok is TokSemi {
          self.pos - 1
        } else {
          self.tok_start
        }
        let query_sql = self.input.unsafe_substring(
          start=body_start,
          end=body_end,
        )
        CreateView(name~, columns~, query~, query_sql~)
      } else {
        raise @types.ParseError("Expected keyword TABLE or VIEW")
      }
    }
    KwInsert => {
      self.next_token()
      if self.tok is KwInto {
        self.next_token()
      } else {
        raise @types.ParseError("Expected keyword INTO")
      }
      let table = self.expect_ident()
      let columns : Array[String] = Array(capacity=4)
      if self.tok is TokLParen {
        self.next_token()
        while true {
          columns.push(self.expect_ident())
          if !self.eat_comma() {
            break
          }
        }
        self.expect_rparen()
      }
      if self.tok is KwValues {
        self.next_token()
        let rows : Array[Array[Expr]] = Array(capacity=4)
        while true {
          self.expect_lparen()
          let row : Array[Expr] = Array(capacity=4)
          while true {
            row.push(self.parse_expr())
            if !self.eat_comma() {
              break
            }
          }
          self.expect_rparen()
          rows.push(row)
          if !self.eat_comma() {
            break
          }
        }
        InsertValues(table~, columns~, rows~)
      } else if self.tok is KwSelect || self.tok is KwWith {
        let query = self.parse_select()
        InsertSelect(table~, columns~, query~)
      } else {
        raise @types.ParseError("Expected keyword VALUES or SELECT")
      }
    }
    _ => Select(self.parse_select())
  }
}

///|
fn Parser::parse_data_type(
  self : Parser,
) -> @types.DataType raise @types.SqlOptError {
  match self.tok {
    KwInt | KwInteger | KwBigint => {
      self.next_token()
      TInt
    }
    KwFloat | KwDouble | KwReal | KwDecimal | KwNumeric => {
      self.next_token()
      if self.tok is TokLParen {
        self.next_token()
        while !(self.tok is TokRParen) && !(self.tok is TokEof) {
          self.next_token()
        }
        self.expect_rparen()
      }
      TFloat
    }
    KwText | KwVarchar | KwChar | KwString => {
      self.next_token()
      if self.tok is TokLParen {
        self.next_token()
        while !(self.tok is TokRParen) && !(self.tok is TokEof) {
          self.next_token()
        }
        self.expect_rparen()
      }
      TStr
    }
    KwBool | KwBoolean => {
      self.next_token()
      TBool
    }
    _ => raise @types.ParseError("Expected SQL column data type")
  }
}

///|
/// Fast non-mutating check whether tokens after `TokIdent` could possibly be `.*`.
/// Rejects `c.mktsegment`, `a + 1`, `a, b`, `a AS x` in 1-2 code unit loads without re-lexing.
fn Parser::peek_may_be_dot_star(self : Parser) -> Bool {
  let n = self.len
  let input = self.input
  let mut p = self.pos
  while p < n && input.code_unit_at(p) == ' ' {
    p += 1
  }
  if p >= n {
    return false
  }
  let nc = input.code_unit_at(p).to_int()
  if nc == 46 {
    p += 1
    while p < n && input.code_unit_at(p) == ' ' {
      p += 1
    }
    if p >= n {
      return false
    }
    let nc2 = input.code_unit_at(p).to_int()
    nc2 == 42 || nc2 <= 32 || nc2 == 45 || nc2 == 47
  } else {
    nc <= 32 || nc == 45 || nc == 47
  }
}

///|
fn Parser::parse_select_item(
  self : Parser,
) -> SelectItem raise @types.SqlOptError {
  if self.tok is TokStar {
    self.next_token()
    return Wildcard
  }
  if self.tok is TokIdent && self.peek_may_be_dot_star() {
    let saved_pos = self.pos
    let saved_start = self.tok_start
    let saved_end = self.tok_end
    let saved_flags = self.tok_flags
    let saved_str = self.tok_str
    let tname = self.ident_string()
    self.next_token()
    if self.tok is TokDot {
      self.next_token()
      if self.tok is TokStar {
        self.next_token()
        return TableWildcard(tname)
      }
    }
    self.pos = saved_pos
    self.tok = TokIdent
    self.tok_start = saved_start
    self.tok_end = saved_end
    self.tok_flags = saved_flags
    self.tok_str = saved_str
  }
  let expr = self.parse_expr()
  let item_alias = self.parse_opt_alias()
  ExprItem(expr~, item_alias~)
}

///|
/// Position of the next non-whitespace/non-comment code unit after the current token.
fn Parser::peek_next_token_pos(self : Parser) -> Int32 {
  let n = self.len
  let input = self.input
  let mut p = self.pos
  while p < n {
    let c = input.code_unit_at(p).to_int()
    if c == 32 || c == 10 || c == 9 || c == 13 {
      p += 1
      continue
    }
    if c == 45 && p + 1 < n && input.code_unit_at(p + 1) == 45 {
      p += 2
      while p < n && input.code_unit_at(p) != '\n' {
        p += 1
      }
      continue
    }
    if c == 47 && p + 1 < n && input.code_unit_at(p + 1) == 42 {
      p += 2
      while p + 1 < n &&
            !(input.code_unit_at(p) == 42 && input.code_unit_at(p + 1) == 47) {
        p += 1
      }
      p += 2
      continue
    }
    return p
  }
  n
}

///|
/// Peek the next non-whitespace/non-comment code unit after the current token.
fn Parser::peek_next_code_unit(self : Parser) -> Int32 {
  let p = self.peek_next_token_pos()
  if p >= self.len {
    -1
  } else {
    self.input.code_unit_at(p).to_int()
  }
}

///|
/// True when the next token after the current one is the keyword `AS`.
fn Parser::peek_next_is_as(self : Parser) -> Bool {
  let p = self.peek_next_token_pos()
  let n = self.len
  let input = self.input
  if p + 1 >= n {
    return false
  }
  let c0 = input.code_unit_at(p).to_int() | 32
  let c1 = input.code_unit_at(p + 1).to_int() | 32
  if c0 != 97 || c1 != 115 {
    return false
  }
  if p + 2 >= n {
    return true
  }
  let c2 = input.code_unit_at(p + 2).to_int()
  !((c2 >= 97 && c2 <= 122) ||
  (c2 >= 65 && c2 <= 90) ||
  (c2 >= 48 && c2 <= 57) ||
  c2 == 95)
}

///|
fn Parser::parse_with_clause(
  self : Parser,
) -> Array[CteDef] raise @types.SqlOptError {
  let ctes : Array[CteDef] = []
  if self.tok is KwWith {
    self.next_token()
    let mut recursive_mode = false
    if self.tok is TokIdent && self.ident_string() == "recursive" {
      if self.peek_next_is_as() {
        // `WITH recursive AS (...)` keeps `recursive` as a CTE name.
      } else if self.peek_next_code_unit() == 40 {
        raise @types.ParseError("Recursive CTEs are not supported")
      } else {
        self.next_token()
        recursive_mode = true
      }
    }
    while true {
      let name = self.expect_ident()
      let columns : Array[String] = []
      if self.tok is TokLParen {
        self.next_token()
        while true {
          columns.push(self.expect_ident())
          if !self.eat_comma() {
            break
          }
        }
        self.expect_rparen()
      }
      if self.tok is KwAs {
        self.next_token()
      } else {
        raise @types.ParseError("Expected keyword AS in WITH clause")
      }
      self.expect_lparen()
      let query = self.parse_select()
      self.expect_rparen()
      ctes.push({ name, columns, query, recursive: recursive_mode, })
      if !self.eat_comma() {
        break
      }
    }
  }
  ctes
}

///|
fn Parser::parse_select_core(
  self : Parser,
) -> SelectStmt raise @types.SqlOptError {
  if self.tok is KwSelect {
    self.next_token()
  } else {
    raise @types.ParseError("Expected keyword SELECT")
  }
  let distinct = if self.tok is KwDistinct {
    self.next_token()
    true
  } else {
    false
  }
  let first_proj = self.parse_select_item()
  let projections : Array[SelectItem] = if self.eat_comma() {
    let items : Array[SelectItem] = Array(capacity=4)
    items.push(first_proj)
    while true {
      items.push(self.parse_select_item())
      if !self.eat_comma() {
        break
      }
    }
    items
  } else {
    [first_proj]
  }
  let from : Array[TableRef] = if self.tok is KwFrom {
    self.next_token()
    let first_ref = self.parse_table_ref()
    if self.eat_comma() {
      let refs : Array[TableRef] = Array(capacity=4)
      refs.push(first_ref)
      while true {
        refs.push(self.parse_table_ref())
        if !self.eat_comma() {
          break
        }
      }
      refs
    } else {
      [first_ref]
    }
  } else {
    []
  }
  let where_clause = if self.tok is KwWhere {
    self.next_token()
    Some(self.parse_expr())
  } else {
    None
  }
  let group_by : Array[Expr] = if self.tok is KwGroup {
    self.next_token()
    self.expect_by()
    let first_gb = self.parse_expr()
    if self.eat_comma() {
      let gbs : Array[Expr] = Array(capacity=4)
      gbs.push(first_gb)
      while true {
        gbs.push(self.parse_expr())
        if !self.eat_comma() {
          break
        }
      }
      gbs
    } else {
      [first_gb]
    }
  } else {
    []
  }
  let having = if self.tok is KwHaving {
    self.next_token()
    Some(self.parse_expr())
  } else {
    None
  }
  {
    ctes: [],
    distinct,
    projections,
    from,
    where_clause,
    group_by,
    having,
    order_by: [],
    limit: None,
    offset: None,
    set_ops: [],
  }
}

///|
fn Parser::parse_order_by_items(
  self : Parser,
) -> Array[OrderByItem] raise @types.SqlOptError {
  let first_expr = self.parse_expr()
  let first_asc = if self.tok is KwDesc {
    self.next_token()
    false
  } else {
    if self.tok is KwAsc {
      self.next_token()
    }
    true
  }
  let first_ob : OrderByItem = { expr: first_expr, asc: first_asc, }
  if self.eat_comma() {
    let obs : Array[OrderByItem] = Array(capacity=4)
    obs.push(first_ob)
    while true {
      let expr = self.parse_expr()
      let asc = if self.tok is KwDesc {
        self.next_token()
        false
      } else {
        if self.tok is KwAsc {
          self.next_token()
        }
        true
      }
      obs.push({ expr, asc, })
      if !self.eat_comma() {
        break
      }
    }
    obs
  } else {
    [first_ob]
  }
}

///|
fn Parser::parse_over_clause(
  self : Parser,
  func : WindowFunc,
  arg : Expr?,
  distinct : Bool,
) -> Expr raise @types.SqlOptError {
  if distinct {
    raise @types.ParseError("DISTINCT is not supported for window functions")
  }
  self.next_token()
  self.expect_lparen()
  let partition_by : Array[Expr] = []
  if self.tok is TokIdent && self.ident_string() == "partition" {
    self.next_token()
    if !(self.tok is KwBy) {
      raise @types.ParseError("Expected keyword BY after PARTITION")
    }
    self.next_token()
    partition_by.push(self.parse_expr())
    while self.eat_comma() {
      partition_by.push(self.parse_expr())
    }
  }
  let mut saw_order = false
  let order_by : Array[OrderByItem] = if self.tok is KwOrder {
    saw_order = true
    self.next_token()
    self.expect_by()
    self.parse_order_by_items()
  } else {
    []
  }
  let frame : WindowFrame? = if self.eat_frame_word("rows") {
    let (lo, hi) = self.parse_frame_bounds(Parser::parse_rows_offset)
    Some(Rows(lo, hi))
  } else if self.eat_frame_word("range") {
    let (lo, hi) = self.parse_frame_bounds(Parser::parse_range_offset)
    Some(Range(lo, hi))
  } else {
    None
  }
  if !saw_order && frame is None && !(self.tok is TokRParen) {
    if self.tok is TokEof {
      self.expect_rparen()
    }
    raise @types.ParseError(
      "Expected keyword PARTITION or ORDER in OVER clause",
    )
  }
  self.expect_rparen()
  Window(func~, arg~, partition_by~, order_by~, frame~)
}

///|
fn Parser::parse_limit_int(
  self : Parser,
  clause : String,
) -> Int32 raise @types.SqlOptError {
  let mut neg = false
  if self.tok is TokMinus {
    neg = true
    self.next_token()
  } else if self.tok is TokPlus {
    self.next_token()
  }
  if self.tok is TokInt {
    let n = self.tok_int
    self.next_token()
    if neg {
      -n
    } else {
      n
    }
  } else if neg && self.tok is TokIntMinAbs {
    self.next_token()
    -2147483647 - 1
  } else {
    raise @types.ParseError("Expected integer after " + clause)
  }
}

///|
fn Parser::parse_select(self : Parser) -> SelectStmt raise @types.SqlOptError {
  self.enter_depth()
  let ctes = self.parse_with_clause()
  let first = self.parse_select_core()
  let set_ops : Array[SetOpBranch] = []
  while true {
    let op : SetOpKind? = match self.tok {
      KwUnion => {
        self.next_token()
        if self.tok is KwAll {
          self.next_token()
          Some(UnionAll)
        } else if self.tok is KwDistinct {
          self.next_token()
          Some(Union)
        } else {
          Some(Union)
        }
      }
      KwIntersect => {
        self.next_token()
        if self.tok is KwDistinct {
          self.next_token()
        }
        Some(Intersect)
      }
      KwExcept => {
        self.next_token()
        if self.tok is KwDistinct {
          self.next_token()
        }
        Some(Except)
      }
      _ => None
    }
    match op {
      Some(kind) => {
        if !(self.tok is KwSelect) {
          raise @types.ParseError("Expected keyword SELECT after set operator")
        }
        let branch = self.parse_select_core()
        set_ops.push({ op: kind, select: branch, })
      }
      None => break
    }
  }
  let order_by : Array[OrderByItem] = if self.tok is KwOrder {
    self.next_token()
    self.expect_by()
    self.parse_order_by_items()
  } else {
    []
  }
  let limit = if self.tok is KwLimit {
    self.next_token()
    Some(self.parse_limit_int("LIMIT"))
  } else {
    None
  }
  let offset = if self.tok is KwOffset {
    self.next_token()
    Some(self.parse_limit_int("OFFSET"))
  } else {
    None
  }
  self.leave_depth()
  { ..first, ctes, order_by, limit, offset, set_ops, }
}

///|
fn Parser::parse_table_factor(
  self : Parser,
) -> TableRef raise @types.SqlOptError {
  if self.tok is TokLParen {
    self.enter_depth()
    self.next_token()
    if self.tok is KwSelect || self.tok is KwWith {
      let sub = self.parse_select()
      self.expect_rparen()
      let tbl_alias = match self.parse_opt_alias() {
        Some(a) => a
        None => ""
      }
      self.leave_depth()
      return SubqueryTable(query=sub, tbl_alias~)
    } else {
      let inner = self.parse_table_ref()
      self.expect_rparen()
      self.leave_depth()
      return inner
    }
  }
  let name = self.expect_ident()
  let tbl_alias = self.parse_opt_alias()
  BaseTable(name~, tbl_alias~)
}

///|
fn Parser::parse_table_ref(self : Parser) -> TableRef raise @types.SqlOptError {
  let mut left = self.parse_table_factor()
  while true {
    let mut natural = false
    if self.tok is KwNatural {
      self.next_token()
      natural = true
    }
    let jk : JoinKind = match self.tok {
      KwJoin => {
        self.next_token()
        Inner
      }
      KwInner => {
        self.next_token()
        self.expect_join()
        Inner
      }
      KwCross => {
        self.next_token()
        self.expect_join()
        Cross
      }
      KwLeft => {
        self.next_token()
        if self.tok is KwOuter {
          self.next_token()
        }
        self.expect_join()
        Left
      }
      KwRight => {
        self.next_token()
        if self.tok is KwOuter {
          self.next_token()
        }
        self.expect_join()
        Right
      }
      KwFull => {
        self.next_token()
        if self.tok is KwOuter {
          self.next_token()
        }
        self.expect_join()
        Full
      }
      KwSemi => {
        self.next_token()
        self.expect_join()
        Semi
      }
      KwAnti => {
        self.next_token()
        self.expect_join()
        Anti
      }
      _ => {
        if natural {
          raise @types.ParseError("Expected keyword JOIN after NATURAL")
        }
        break
      }
    }
    if natural && (jk == Semi || jk == Anti) {
      raise @types.ParseError("NATURAL is not supported for SEMI/ANTI JOIN")
    }
    let right = self.parse_table_factor()
    let mut on_cond : Expr? = None
    let using_cols : Array[String] = []
    if natural && (self.tok is KwOn || self.tok is KwUsing) {
      raise @types.ParseError(
        "a NATURAL join may not have an ON or USING clause",
      )
    }
    if self.tok is KwOn {
      self.next_token()
      on_cond = Some(self.parse_expr())
    } else if self.tok is KwUsing {
      if jk == Semi || jk == Anti {
        raise @types.ParseError("USING is not supported for SEMI/ANTI JOIN")
      }
      self.next_token()
      self.expect_lparen()
      while true {
        using_cols.push(self.expect_ident())
        if !self.eat_comma() {
          break
        }
      }
      self.expect_rparen()
    }
    let eff_kind : JoinKind = if jk == Cross &&
      (using_cols.length() > 0 || natural) {
      Inner
    } else {
      jk
    }
    left = JoinTable(
      left~,
      kind=eff_kind,
      right~,
      on_cond~,
      using_cols~,
      natural~,
    )
  }
  left
}

///|
fn Parser::parse_expr(self : Parser) -> Expr raise @types.SqlOptError {
  self.enter_depth()
  let e = self.parse_or()
  self.leave_depth()
  e
}

///|
fn Parser::parse_or(self : Parser) -> Expr raise @types.SqlOptError {
  let mut left = self.parse_and()
  let mut chain = 0
  while self.tok is KwOr {
    chain += 1
    if chain > 256 {
      raise @types.ParseError("Expression or query nesting depth exceeded")
    }
    self.next_token()
    let right = self.parse_and()
    left = Binary(op=Or, left, right)
  }
  left
}

///|
fn Parser::parse_and(self : Parser) -> Expr raise @types.SqlOptError {
  let mut left = self.parse_not()
  let mut chain = 0
  while self.tok is KwAnd {
    chain += 1
    if chain > 256 {
      raise @types.ParseError("Expression or query nesting depth exceeded")
    }
    self.next_token()
    let right = self.parse_not()
    left = Binary(op=And, left, right)
  }
  left
}

///|
fn Parser::parse_not(self : Parser) -> Expr raise @types.SqlOptError {
  if self.tok is KwNot {
    self.enter_depth()
    self.next_token()
    if self.tok is KwExists {
      self.next_token()
      self.expect_lparen()
      let q = self.parse_select()
      self.expect_rparen()
      self.leave_depth()
      return Exists(negated=true, query=q)
    }
    let inner = self.parse_not()
    self.leave_depth()
    return Unary(op=Not, inner)
  }
  if self.tok is KwExists {
    self.next_token()
    self.expect_lparen()
    let q = self.parse_select()
    self.expect_rparen()
    return Exists(negated=false, query=q)
  }
  self.parse_comparison()
}

///|
fn Parser::parse_special_cmp(
  self : Parser,
  left : Expr,
  negated : Bool,
) -> Expr raise @types.SqlOptError {
  match self.tok {
    KwIn => {
      self.next_token()
      self.expect_lparen()
      if self.tok is KwSelect || self.tok is KwWith {
        let q = self.parse_select()
        self.expect_rparen()
        return InSubquery(expr=left, negated~, query=q)
      }
      let first_item = self.parse_expr()
      let list : Array[Expr] = if self.eat_comma() {
        let arr : Array[Expr] = Array(capacity=4)
        arr.push(first_item)
        while true {
          arr.push(self.parse_expr())
          if !self.eat_comma() {
            break
          }
        }
        arr
      } else {
        [first_item]
      }
      self.expect_rparen()
      InList(expr=left, negated~, list~)
    }
    KwBetween => {
      self.next_token()
      let low = self.parse_additive()
      if self.tok is KwAnd {
        self.next_token()
      } else {
        raise @types.ParseError("Expected keyword AND")
      }
      let high = self.parse_additive()
      Between(expr=left, negated~, low~, high~)
    }
    KwLike => {
      self.next_token()
      let pat = self.parse_additive()
      let like_expr = Binary(op=Like, left, pat)
      if negated {
        Unary(op=Not, like_expr)
      } else {
        like_expr
      }
    }
    _ => raise @types.ParseError("Unexpected NOT after expression")
  }
}

///|
fn Parser::parse_comparison(self : Parser) -> Expr raise @types.SqlOptError {
  let left = self.parse_additive()
  match self.tok {
    TokEq => {
      self.next_token()
      Binary(op=Eq, left, self.parse_additive())
    }
    TokNe => {
      self.next_token()
      Binary(op=Ne, left, self.parse_additive())
    }
    TokLt => {
      self.next_token()
      Binary(op=Lt, left, self.parse_additive())
    }
    TokLe => {
      self.next_token()
      Binary(op=Le, left, self.parse_additive())
    }
    TokGt => {
      self.next_token()
      Binary(op=Gt, left, self.parse_additive())
    }
    TokGe => {
      self.next_token()
      Binary(op=Ge, left, self.parse_additive())
    }
    KwIs => {
      self.next_token()
      if self.tok is KwNot {
        self.next_token()
        self.expect_null()
        Unary(op=IsNotNull, left)
      } else {
        self.expect_null()
        Unary(op=IsNull, left)
      }
    }
    KwIn | KwBetween | KwLike => self.parse_special_cmp(left, false)
    KwNot => {
      self.next_token()
      self.parse_special_cmp(left, true)
    }
    _ => left
  }
}

///|
fn Parser::parse_additive(self : Parser) -> Expr raise @types.SqlOptError {
  let mut left = self.parse_multiplicative()
  let mut chain = 0
  while true {
    chain += 1
    if chain > 256 {
      raise @types.ParseError("Expression or query nesting depth exceeded")
    }
    match self.tok {
      TokPlus => {
        self.next_token()
        left = Binary(op=Add, left, self.parse_multiplicative())
      }
      TokMinus => {
        self.next_token()
        left = Binary(op=Sub, left, self.parse_multiplicative())
      }
      _ => break
    }
  }
  left
}

///|
fn Parser::parse_multiplicative(self : Parser) -> Expr raise @types.SqlOptError {
  let mut left = self.parse_unary()
  let mut chain = 0
  while true {
    chain += 1
    if chain > 256 {
      raise @types.ParseError("Expression or query nesting depth exceeded")
    }
    match self.tok {
      TokStar => {
        self.next_token()
        left = Binary(op=Mul, left, self.parse_unary())
      }
      TokSlash => {
        self.next_token()
        left = Binary(op=Div, left, self.parse_unary())
      }
      TokPercent => {
        self.next_token()
        left = Binary(op=Mod, left, self.parse_unary())
      }
      _ => break
    }
  }
  left
}

///|
fn Parser::parse_unary(self : Parser) -> Expr raise @types.SqlOptError {
  match self.tok {
    TokMinus => {
      self.enter_depth()
      self.next_token()
      if self.tok is TokIntMinAbs {
        self.next_token()
        self.leave_depth()
        Lit(Int(-2147483647 - 1))
      } else {
        let inner = self.parse_unary()
        self.leave_depth()
        match inner {
          Lit(Int(v)) =>
            if v == -2147483647 - 1 {
              Unary(op=Neg, inner)
            } else {
              Lit(Int(-v))
            }
          Lit(Float(v)) => Lit(Float(-v))
          _ => Unary(op=Neg, inner)
        }
      }
    }
    TokPlus => {
      self.enter_depth()
      self.next_token()
      let inner = self.parse_unary()
      self.leave_depth()
      inner
    }
    _ => self.parse_primary()
  }
}

///|
fn Parser::parse_agg_or_ident(
  self : Parser,
  func : AggFunc,
  lower_name : String,
  is_count : Bool,
) -> Expr raise @types.SqlOptError {
  self.next_token()
  if self.tok is TokLParen {
    self.next_token()
    if is_count && self.tok is TokStar {
      self.next_token()
      self.expect_rparen()
      if self.tok is TokIdent && self.ident_string() == "over" {
        return self.parse_over_clause(CountStar, None, false)
      }
      return Agg(func=CountStar, distinct=false, arg=None)
    }
    let distinct = if self.tok is KwDistinct {
      self.next_token()
      true
    } else {
      false
    }
    let arg = self.parse_expr()
    self.expect_rparen()
    if self.tok is TokIdent && self.ident_string() == "over" {
      if func == Min || func == Max {
        raise @types.ParseError("Unsupported window function: " + func.label())
      }
      let wfunc : WindowFunc = match func {
        Count => Count
        Sum => Sum
        Avg => Avg
        _ => CountStar
      }
      return self.parse_over_clause(wfunc, Some(arg), distinct)
    }
    Agg(func~, distinct~, arg=Some(arg))
  } else if self.tok is TokDot {
    self.next_token()
    let sub = self.expect_ident()
    ColRef(table=Some(lower_name), name=sub)
  } else {
    ColRef(table=None, name=lower_name)
  }
}

///|
fn Parser::parse_primary(self : Parser) -> Expr raise @types.SqlOptError {
  match self.tok {
    TokIdent => {
      let name = self.ident_string()
      self.next_token()
      if self.tok is TokLParen {
        let ranking : WindowFunc? = match name {
          "row_number" => Some(RowNumber)
          "rank" => Some(Rank)
          "dense_rank" => Some(DenseRank)
          _ => None
        }
        if ranking is Some(wfunc) {
          self.next_token()
          if !(self.tok is TokRParen) {
            if wfunc == DenseRank {
              raise @types.ParseError("DENSE_RANK takes no arguments")
            }
            raise @types.ParseError("ROW_NUMBER/RANK take no arguments")
          }
          self.next_token()
          if !(self.tok is TokIdent && self.ident_string() == "over") {
            if wfunc == DenseRank {
              raise @types.ParseError("DENSE_RANK requires an OVER clause")
            }
            raise @types.ParseError("ROW_NUMBER/RANK require an OVER clause")
          }
          return self.parse_over_clause(wfunc, None, false)
        }
      }
      if self.tok is TokDot {
        self.next_token()
        let col = self.expect_ident()
        ColRef(table=Some(name), name=col)
      } else {
        ColRef(table=None, name~)
      }
    }
    KwWith => {
      self.next_token()
      if self.tok is TokDot {
        self.next_token()
        let col = self.expect_ident()
        ColRef(table=Some("with"), name=col)
      } else {
        ColRef(table=None, name="with")
      }
    }
    KwNatural => {
      self.next_token()
      if self.tok is TokDot {
        self.next_token()
        let col = self.expect_ident()
        ColRef(table=Some("natural"), name=col)
      } else {
        ColRef(table=None, name="natural")
      }
    }
    KwView => {
      self.next_token()
      if self.tok is TokDot {
        self.next_token()
        let col = self.expect_ident()
        ColRef(table=Some("view"), name=col)
      } else {
        ColRef(table=None, name="view")
      }
    }
    KwRight => {
      self.next_token()
      if self.tok is TokDot {
        self.next_token()
        let col = self.expect_ident()
        ColRef(table=Some("right"), name=col)
      } else {
        ColRef(table=None, name="right")
      }
    }
    KwFull => {
      self.next_token()
      if self.tok is TokDot {
        self.next_token()
        let col = self.expect_ident()
        ColRef(table=Some("full"), name=col)
      } else {
        ColRef(table=None, name="full")
      }
    }
    TokInt => {
      let v = self.tok_int
      self.next_token()
      Lit(Int(v))
    }
    TokIntMinAbs => raise @types.ParseError("Integer literal overflow")
    TokFloat => {
      let v = self.tok_float
      self.next_token()
      Lit(Float(v))
    }
    TokStr => {
      let s = self.tok_str
      self.next_token()
      Lit(Str(s))
    }
    TokLParen => {
      self.next_token()
      let e = self.parse_expr()
      self.expect_rparen()
      e
    }
    KwCount => self.parse_agg_or_ident(Count, "count", true)
    KwSum => self.parse_agg_or_ident(Sum, "sum", false)
    KwAvg => self.parse_agg_or_ident(Avg, "avg", false)
    KwMin => self.parse_agg_or_ident(Min, "min", false)
    KwMax => self.parse_agg_or_ident(Max, "max", false)
    KwCase => {
      self.next_token()
      let branches : Array[(Expr, Expr)] = Array(capacity=2)
      while self.tok is KwWhen {
        self.next_token()
        let cond = self.parse_expr()
        if self.tok is KwThen {
          self.next_token()
        } else {
          raise @types.ParseError("Expected keyword THEN")
        }
        let val = self.parse_expr()
        branches.push((cond, val))
      }
      if branches.length() == 0 {
        raise @types.ParseError("CASE requires at least one WHEN branch")
      }
      let else_expr = if self.tok is KwElse {
        self.next_token()
        Some(self.parse_expr())
      } else {
        None
      }
      if self.tok is KwEnd {
        self.next_token()
      } else {
        raise @types.ParseError("Expected keyword END")
      }
      CaseWhen(branches~, else_expr~)
    }
    KwCoalesce => {
      self.next_token()
      self.expect_lparen()
      let first_arg = self.parse_expr()
      let args : Array[Expr] = if self.eat_comma() {
        let arr : Array[Expr] = Array(capacity=4)
        arr.push(first_arg)
        while true {
          arr.push(self.parse_expr())
          if !self.eat_comma() {
            break
          }
        }
        arr
      } else {
        [first_arg]
      }
      self.expect_rparen()
      Coalesce(args)
    }
    KwTrue => {
      self.next_token()
      Lit(Bool(true))
    }
    KwFalse => {
      self.next_token()
      Lit(Bool(false))
    }
    KwNull => {
      self.next_token()
      Lit(Null)
    }
    KwText => {
      self.next_token()
      if self.tok is TokDot {
        self.next_token()
        let col = self.expect_ident()
        ColRef(table=Some("text"), name=col)
      } else {
        ColRef(table=None, name="text")
      }
    }
    _ => raise @types.ParseError("Unexpected token in expression")
  }
}

///|
/// Parse a single SQL statement (`;` optional).
pub fn parse_sql(input : String) -> Stmt raise @types.SqlOptError {
  let parser = Parser::new(input)
  let stmt = parser.parse_stmt()
  if parser.tok is TokSemi {
    parser.next_token()
  }
  if !(parser.tok is TokEof) {
    raise @types.ParseError("Unexpected trailing tokens after SQL statement")
  }
  stmt
}

///|
/// Parse a semicolon-separated SQL script of zero or more statements.
pub fn parse_script(input : String) -> Array[Stmt] raise @types.SqlOptError {
  let parser = Parser::new(input)
  let stmts : Array[Stmt] = []
  while true {
    while parser.tok is TokSemi {
      parser.next_token()
    }
    if parser.tok is TokEof {
      break
    }
    stmts.push(parser.parse_stmt())
    if !(parser.tok is TokEof) {
      if parser.tok is TokSemi {
        parser.next_token()
      } else {
        raise @types.ParseError("Expected ';'")
      }
    }
  }
  stmts
}

///|
/// Parse a single `SELECT` query directly without allocating a `Stmt::Select` wrapper.
pub fn parse_select_sql(input : String) -> SelectStmt raise @types.SqlOptError {
  let parser = Parser::new(input)
  match parser.tok {
    KwSelect | KwWith => {
      let sel = parser.parse_select()
      if parser.tok is TokSemi {
        parser.next_token()
      }
      if !(parser.tok is TokEof) {
        raise @types.ParseError(
          "Unexpected trailing tokens after SQL statement",
        )
      }
      sel
    }
    KwExplain | KwAnalyze | KwCreate | KwInsert =>
      raise @types.ParseError("Expected a SELECT statement")
    _ => raise @types.ParseError("Expected keyword SELECT")
  }
}
