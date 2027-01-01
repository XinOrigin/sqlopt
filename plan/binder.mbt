///|
/// SQL Binder: resolves AST identifiers, scopes, subqueries, aggregates, and types
/// into `BoundQuery` (`LogicalPlan` with globally unique `ColId`s).

///|
priv struct BindCtx {
  catalog : @types.Catalog
  mut next_col_id : Int32
  mut next_rel_id : Int32
  col_names : Map[ColId, String]
  col_to_rel : Map[ColId, Int32]
  hidden_cols : Map[ColId, Bool]
  raw_hidden : Map[ColId, Bool]
  not_qualified : Map[ColId, Bool]
  mut ctes : Map[String, @sql.CteDef]
  resolving : Map[String, Bool]
  mut cte_depth : Int32
  mut cte_expansions : Int32
  resolving_views : Map[String, Bool]
  mut view_depth : Int32
  mut view_expansions : Int32
}

///|
fn normalize_limit(limit : Int32?) -> Int32? {
  match limit {
    Some(n) => if n < 0 { None } else { Some(n) }
    None => None
  }
}

///|
fn BindCtx::alloc_col(
  self : BindCtx,
  rel_id : Int32,
  display_name : String,
) -> ColId {
  let cid : ColId = { id: self.next_col_id, }
  self.next_col_id += 1
  self.col_names[cid] = display_name
  if rel_id >= 0 {
    self.col_to_rel[cid] = rel_id
  }
  cid
}

///|
fn BindCtx::alloc_rel(self : BindCtx) -> Int32 {
  let rid = self.next_rel_id
  self.next_rel_id += 1
  rid
}

///|
priv struct Scope {
  cols : Array[ColMeta]
  qualified_cols : Array[ColMeta]
  outer : Scope?
  aliases : Map[String, BExpr]
}

///|
fn Scope::resolve_col(
  self : Scope,
  table : String?,
  name : String,
  in_outer : Bool,
) -> (ColMeta, Bool) raise @types.SqlOptError {
  let target_col = name.to_lower()
  let matches : Array[ColMeta] = []
  match table {
    Some(tbl) => {
      let target_tbl = tbl.to_lower()
      for c in self.qualified_cols {
        if c.table_alias == target_tbl && c.name == target_col {
          matches.push(c)
        }
      }
    }
    None =>
      for c in self.cols {
        if c.name == target_col {
          matches.push(c)
        }
      }
  }
  if matches.length() == 1 {
    return (matches[0], in_outer)
  }
  if matches.length() > 1 {
    raise @types.BindError("Ambiguous column reference: " + name)
  }
  // Check SELECT-alias map if unqualified in current scope
  match (table, in_outer) {
    (None, false) =>
      match self.aliases.get(target_col) {
        Some(Col(cid)) =>
          for c in self.cols {
            if c.col_id == cid {
              return (c, false)
            }
          }
        _ => ()
      }
    _ => ()
  }
  match self.outer {
    Some(parent) => parent.resolve_col(table, name, true)
    None => {
      let prefix = match table {
        Some(t) => t + "."
        None => ""
      }
      raise @types.BindError("Unknown column: " + prefix + name)
    }
  }
}

///|
fn infer_expr_type(
  expr : BExpr,
  col_types : Map[ColId, @types.DataType],
) -> @types.DataType {
  match expr {
    Lit(v) => v.data_type()
    Col(cid) | OuterCol(cid) =>
      match col_types.get(cid) {
        Some(t) => t
        None => TNull
      }
    Unary(op=Neg, e) => infer_expr_type(e, col_types)
    Unary(op=Not | IsNull | IsNotNull, _) => TBool
    Binary(op=Eq | Ne | Lt | Le | Gt | Ge | Like | And | Or, _, _) => TBool
    Binary(op=Add | Sub | Mul | Div | Mod, l, r) => {
      let lt = infer_expr_type(l, col_types)
      let rt = infer_expr_type(r, col_types)
      if lt == TFloat || rt == TFloat {
        TFloat
      } else {
        TInt
      }
    }
    InList(..) | ExistsSubq(..) | InSubq(..) => TBool
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        let bt = infer_expr_type(b.1, col_types)
        if bt != TNull {
          return bt
        }
      }
      match else_expr {
        Some(el) => infer_expr_type(el, col_types)
        None => TNull
      }
    }
    Coalesce(args) => {
      for a in args {
        let at = infer_expr_type(a, col_types)
        if at != TNull {
          return at
        }
      }
      TNull
    }
  }
}

///|
fn register_schema_types(
  cols : Array[ColMeta],
  col_types : Map[ColId, @types.DataType],
) -> Unit {
  for c in cols {
    col_types[c.col_id] = c.col_type
  }
}

///|
fn BindCtx::wrap_derived(
  self : BindCtx,
  sub_bound : (LogicalPlan, Array[String]),
  eff_alias : String,
  col_types : Map[ColId, @types.DataType],
) -> LogicalPlan {
  let rel_id = self.alloc_rel()
  let sub_schema = sub_bound.0.schema()
  let exprs : Array[(ColId, BExpr)] = []
  let out_cols : Array[ColMeta] = []
  for i in 0..<sub_schema.length() {
    let sc = sub_schema[i]
    let out_name = sub_bound.1[i].to_lower()
    let new_cid = self.alloc_col(rel_id, eff_alias + "." + out_name)
    col_types[new_cid] = sc.col_type
    exprs.push((new_cid, Col(sc.col_id)))
    out_cols.push({
      col_id: new_cid,
      rel_id,
      table_alias: eff_alias,
      base_table: "",
      base_col: "",
      name: out_name,
      col_type: sc.col_type,
      nullable: sc.nullable,
    })
  }
  LProject(input=sub_bound.0, exprs~, out_cols~)
}

///|
fn BindCtx::bind_table_ref(
  self : BindCtx,
  tref : @sql.TableRef,
  outer_scope : Scope?,
  col_types : Map[ColId, @types.DataType],
) -> LogicalPlan raise @types.SqlOptError {
  match tref {
    BaseTable(name~, tbl_alias~) => {
      let lname = name.to_lower()
      match self.ctes.get(lname) {
        Some(cte_def) => {
          match self.resolving.get(lname) {
            Some(true) =>
              raise @types.BindError("Circular CTE reference: " + name)
            _ => ()
          }
          self.cte_depth += 1
          if self.cte_depth > 64 {
            self.cte_depth -= 1
            raise @types.BindError("CTE nesting too deep: " + name)
          }
          self.cte_expansions += 1
          if self.cte_expansions > 2000 {
            self.cte_depth -= 1
            raise @types.BindError("CTE expansion limit exceeded: " + name)
          }
          self.resolving[lname] = true
          let sub_bound = if cte_def.query.set_ops.length() > 0 {
            self.bind_set_op_plan(cte_def.query, None, col_types)
          } else {
            self.bind_select_internal(cte_def.query, None, col_types)
          }
          self.resolving[lname] = false
          self.cte_depth -= 1
          let eff_alias = match tbl_alias {
            Some(a) => a.to_lower()
            None => lname
          }
          let out_names : Array[String] = if cte_def.columns.length() > 0 {
            if sub_bound.1.length() != cte_def.columns.length() {
              raise @types.BindError(
                "table " +
                cte_def.name +
                " has " +
                sub_bound.1.length().to_string() +
                " values for " +
                cte_def.columns.length().to_string() +
                " columns",
              )
            }
            cte_def.columns
          } else {
            sub_bound.1
          }
          self.wrap_derived((sub_bound.0, out_names), eff_alias, col_types)
        }
        None =>
          match self.catalog.get_view(lname) {
            Some(view) => {
              match self.resolving_views.get(lname) {
                Some(true) =>
                  raise @types.BindError("Circular view reference: " + name)
                _ => ()
              }
              self.view_depth += 1
              if self.view_depth > 64 {
                self.view_depth -= 1
                raise @types.BindError("View nesting too deep: " + name)
              }
              self.view_expansions += 1
              if self.view_expansions > 2000 {
                self.view_depth -= 1
                raise @types.BindError("View expansion limit exceeded: " + name)
              }
              let view_query = @sql.parse_select_sql(view.query_sql)
              let saved_ctes = self.ctes
              self.ctes = {}
              self.resolving_views[lname] = true
              let sub_bound = self.bind_select_internal(
                view_query,
                None,
                col_types,
              )
              self.resolving_views[lname] = false
              self.ctes = saved_ctes
              self.view_depth -= 1
              let out_names = if view.columns.length() > 0 {
                if sub_bound.1.length() != view.columns.length() {
                  raise @types.BindError(
                    "expected " +
                    view.columns.length().to_string() +
                    " columns for '" +
                    lname +
                    "' but got " +
                    sub_bound.1.length().to_string(),
                  )
                }
                view.columns
              } else {
                sub_bound.1
              }
              let eff_alias = match tbl_alias {
                Some(a) => a.to_lower()
                None => lname
              }
              self.wrap_derived((sub_bound.0, out_names), eff_alias, col_types)
            }
            None => {
              let tbl = match self.catalog.get_table(name) {
                Some(t) => t
                None => raise @types.BindError("Unknown table: " + name)
              }
              let rel_id = self.alloc_rel()
              let eff_alias = match tbl_alias {
                Some(a) => a.to_lower()
                None => tbl.name
              }
              let out_cols : Array[ColMeta] = []
              for c in tbl.columns {
                let cname = c.name.to_lower()
                let cid = self.alloc_col(rel_id, eff_alias + "." + cname)
                let meta : ColMeta = {
                  col_id: cid,
                  rel_id,
                  table_alias: eff_alias,
                  base_table: tbl.name,
                  base_col: cname,
                  name: cname,
                  col_type: c.col_type,
                  nullable: c.nullable,
                }
                col_types[cid] = c.col_type
                out_cols.push(meta)
              }
              LScan(
                rel_id~,
                table_name=tbl.name,
                table_alias=eff_alias,
                pushed_preds=[],
                out_cols~,
              )
            }
          }
      }
    }
    SubqueryTable(query~, tbl_alias~) => {
      let sub_bound = self.bind_select_internal(query, outer_scope, col_types)
      self.wrap_derived(sub_bound, tbl_alias.to_lower(), col_types)
    }
    JoinTable(left~, kind~, right~, on_cond~, using_cols~, natural~) => {
      let lplan = self.bind_table_ref(left, outer_scope, col_types)
      let rplan = self.bind_table_ref(right, outer_scope, col_types)
      let combined_cols : Array[ColMeta] = []
      for c in lplan.schema() {
        let adjusted : ColMeta = if kind == Right || kind == Full {
          { ..c, nullable: true, }
        } else {
          c
        }
        combined_cols.push(adjusted)
      }
      for c in rplan.schema() {
        let adjusted : ColMeta = if kind == Left || kind == Full {
          { ..c, nullable: true, }
        } else {
          c
        }
        combined_cols.push(adjusted)
      }
      let eff_using : Array[String] = if natural {
        let l_schema = lplan.schema()
        let r_schema = rplan.schema()
        let common : Array[String] = []
        let seen_common : Map[String, Bool] = Map([])
        for lc in l_schema {
          if self.hidden_cols.contains(lc.col_id) {
            continue
          }
          let lname = lc.name.to_lower()
          if seen_common.contains(lname) {
            continue
          }
          let mut found = false
          for rc in r_schema {
            if !self.hidden_cols.contains(rc.col_id) &&
              rc.name.to_lower() == lname {
              found = true
              break
            }
          }
          if found {
            seen_common[lname] = true
            common.push(lname)
          }
        }
        common
      } else {
        using_cols
      }
      let mut bound_cond : BExpr? = None
      let using_pairs : Array[(ColMeta, ColMeta)] = []
      if eff_using.length() > 0 {
        let l_schema = lplan.schema()
        let r_schema = rplan.schema()
        let seen_using : Map[String, Bool] = Map([])
        for raw_name in eff_using {
          let lname = raw_name.to_lower()
          if seen_using.contains(lname) {
            continue
          }
          seen_using[lname] = true
          let mut lmatch : ColMeta? = None
          for c in l_schema {
            if lmatch is None &&
              c.name == lname &&
              !self.hidden_cols.contains(c.col_id) {
              lmatch = Some(c)
            }
          }
          let mut rmatch : ColMeta? = None
          for c in r_schema {
            if rmatch is None &&
              c.name == lname &&
              !self.hidden_cols.contains(c.col_id) {
              rmatch = Some(c)
            }
          }
          match (lmatch, rmatch) {
            (Some(lc), Some(rc)) => {
              self.hidden_cols[rc.col_id] = true
              if kind == Right || kind == Full {
                self.hidden_cols[lc.col_id] = true
                self.raw_hidden[lc.col_id] = true
                using_pairs.push((lc, rc))
              }
              let eq = Binary(op=Eq, Col(lc.col_id), Col(rc.col_id))
              bound_cond = match bound_cond {
                Some(prev) => Some(Binary(op=And, prev, eq))
                None => Some(eq)
              }
            }
            _ =>
              raise @types.BindError(
                "cannot join using column " +
                raw_name +
                " - column not present in both tables",
              )
          }
        }
      }
      let visible_combined : Array[ColMeta] = if self.hidden_cols.is_empty() {
        combined_cols
      } else {
        let vc : Array[ColMeta] = []
        for c in combined_cols {
          if !self.hidden_cols.contains(c.col_id) {
            vc.push(c)
          }
        }
        vc
      }
      let qualified_combined : Array[ColMeta] = if self.not_qualified.is_empty() {
        combined_cols
      } else {
        let qc : Array[ColMeta] = []
        for c in combined_cols {
          if !self.not_qualified.contains(c.col_id) {
            qc.push(c)
          }
        }
        qc
      }
      let join_scope : Scope = {
        cols: visible_combined,
        qualified_cols: qualified_combined,
        outer: outer_scope,
        aliases: {},
      }
      match on_cond {
        Some(e) => {
          let bc = self.bind_expr(e, join_scope, col_types)
          bound_cond = match bound_cond {
            Some(prev) => Some(Binary(op=And, prev, bc))
            None => Some(bc)
          }
        }
        None => ()
      }
      let out_cols : Array[ColMeta] = if kind == Semi || kind == Anti {
        lplan.schema().copy()
      } else {
        combined_cols
      }
      let join_node = LJoin(
        left=lplan,
        right=rplan,
        kind~,
        cond=bound_cond,
        out_cols~,
      )
      if (kind == Right || kind == Full) && using_pairs.length() > 0 {
        let proj_exprs : Array[(ColId, BExpr)] = []
        let proj_cols : Array[ColMeta] = []
        let merged_for : Map[ColId, (ColMeta, ColId)] = Map([])
        for pair in using_pairs {
          let (lc, rc) = pair
          let cc = self.alloc_col(lc.rel_id, lc.table_alias + "." + lc.name)
          let cc_meta : ColMeta = {
            col_id: cc,
            rel_id: lc.rel_id,
            table_alias: lc.table_alias,
            base_table: lc.base_table,
            base_col: lc.base_col,
            name: lc.name,
            col_type: lc.col_type,
            nullable: true,
          }
          col_types[cc] = lc.col_type
          self.not_qualified[cc] = true
          merged_for[lc.col_id] = (cc_meta, rc.col_id)
        }
        for c in combined_cols {
          proj_exprs.push((c.col_id, Col(c.col_id)))
          proj_cols.push(c)
          match merged_for.get(c.col_id) {
            Some(entry) => {
              let (cc_meta, rc_id) = entry
              proj_exprs.push(
                (cc_meta.col_id, Coalesce([Col(c.col_id), Col(rc_id)])),
              )
              proj_cols.push(cc_meta)
            }
            None => ()
          }
        }
        LProject(input=join_node, exprs=proj_exprs, out_cols=proj_cols)
      } else {
        join_node
      }
    }
  }
}

///|
fn BindCtx::bind_expr(
  self : BindCtx,
  expr : @sql.Expr,
  scope : Scope,
  col_types : Map[ColId, @types.DataType],
) -> BExpr raise @types.SqlOptError {
  match expr {
    Lit(v) => Lit(v)
    ColRef(table=None, name~) => {
      let lname = name.to_lower()
      match scope.aliases.get(lname) {
        Some(aliased_expr) => aliased_expr
        None => {
          let (meta, is_outer) = scope.resolve_col(None, lname, false)
          if is_outer {
            OuterCol(meta.col_id)
          } else {
            Col(meta.col_id)
          }
        }
      }
    }
    ColRef(table=Some(t), name~) => {
      let (meta, is_outer) = scope.resolve_col(Some(t), name, false)
      if is_outer {
        OuterCol(meta.col_id)
      } else {
        Col(meta.col_id)
      }
    }
    Unary(op~, e) => Unary(op~, self.bind_expr(e, scope, col_types))
    Binary(op~, l, r) =>
      Binary(
        op~,
        self.bind_expr(l, scope, col_types),
        self.bind_expr(r, scope, col_types),
      )
    Between(expr=e, negated~, low~, high~) => {
      let be = self.bind_expr(e, scope, col_types)
      let blow = self.bind_expr(low, scope, col_types)
      let bhigh = self.bind_expr(high, scope, col_types)
      let range = BExpr::Binary(
        op=And,
        Binary(op=Ge, be, blow),
        Binary(op=Le, be, bhigh),
      )
      if negated {
        Unary(op=Not, range)
      } else {
        range
      }
    }
    InList(expr=e, negated~, list~) => {
      let be = self.bind_expr(e, scope, col_types)
      let blist : Array[BExpr] = []
      for item in list {
        blist.push(self.bind_expr(item, scope, col_types))
      }
      InList(expr=be, negated~, list=blist)
    }
    InSubquery(expr=e, negated~, query~) => {
      let be = self.bind_expr(e, scope, col_types)
      let (sub_plan, _) = self.bind_select_internal(
        query,
        Some(scope),
        col_types,
      )
      if sub_plan.schema().length() != 1 {
        raise @types.BindError("IN subquery must project exactly 1 column")
      }
      InSubq(expr=be, negated~, subquery=sub_plan)
    }
    Exists(negated~, query~) => {
      let (sub_plan, _) = self.bind_select_internal(
        query,
        Some(scope),
        col_types,
      )
      ExistsSubq(negated~, subquery=sub_plan)
    }
    Agg(..) =>
      raise @types.BindError(
        "Aggregate function is not allowed in WHERE or JOIN ON clause",
      )
    Window(..) =>
      raise @types.BindError(
        "Window functions are not allowed in WHERE, JOIN ON, GROUP BY, or HAVING",
      )
    CaseWhen(branches~, else_expr~) => {
      let bbs : Array[(BExpr, BExpr)] = []
      for b in branches {
        bbs.push(
          (
            self.bind_expr(b.0, scope, col_types),
            self.bind_expr(b.1, scope, col_types),
          ),
        )
      }
      let bel = match else_expr {
        Some(el) => Some(self.bind_expr(el, scope, col_types))
        None => None
      }
      CaseWhen(branches=bbs, else_expr=bel)
    }
    Coalesce(args) => {
      let bargs : Array[BExpr] = []
      for a in args {
        bargs.push(self.bind_expr(a, scope, col_types))
      }
      Coalesce(bargs)
    }
  }
}

///|
fn expr_contains_agg(expr : @sql.Expr) -> Bool {
  match expr {
    Agg(..) => true
    Lit(_) | ColRef(..) => false
    Unary(op=_, e) => expr_contains_agg(e)
    Binary(op=_, l, r) => expr_contains_agg(l) || expr_contains_agg(r)
    Between(expr=e, low~, high~, ..) =>
      expr_contains_agg(e) || expr_contains_agg(low) || expr_contains_agg(high)
    InList(expr=e, list~, ..) => {
      if expr_contains_agg(e) {
        return true
      }
      for item in list {
        if expr_contains_agg(item) {
          return true
        }
      }
      false
    }
    InSubquery(expr=e, ..) => expr_contains_agg(e)
    Exists(..) => false
    Window(arg~, partition_by~, order_by~, ..) => {
      match arg {
        Some(a) => if expr_contains_agg(a) { return true }
        None => ()
      }
      for p in partition_by {
        if expr_contains_agg(p) {
          return true
        }
      }
      for ob in order_by {
        if expr_contains_agg(ob.expr) {
          return true
        }
      }
      false
    }
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        if expr_contains_agg(b.0) || expr_contains_agg(b.1) {
          return true
        }
      }
      match else_expr {
        Some(el) => expr_contains_agg(el)
        None => false
      }
    }
    Coalesce(args) => {
      for a in args {
        if expr_contains_agg(a) {
          return true
        }
      }
      false
    }
  }
}

///|
fn expr_contains_window(expr : @sql.Expr) -> Bool {
  match expr {
    Window(..) => true
    Lit(_) | ColRef(..) | Agg(..) => false
    Unary(op=_, e) => expr_contains_window(e)
    Binary(op=_, l, r) => expr_contains_window(l) || expr_contains_window(r)
    Between(expr=e, low~, high~, ..) =>
      expr_contains_window(e) ||
      expr_contains_window(low) ||
      expr_contains_window(high)
    InList(expr=e, list~, ..) => {
      if expr_contains_window(e) {
        return true
      }
      for item in list {
        if expr_contains_window(item) {
          return true
        }
      }
      false
    }
    InSubquery(expr=e, ..) => expr_contains_window(e)
    Exists(..) => false
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        if expr_contains_window(b.0) || expr_contains_window(b.1) {
          return true
        }
      }
      match else_expr {
        Some(el) => expr_contains_window(el)
        None => false
      }
    }
    Coalesce(args) => {
      for a in args {
        if expr_contains_window(a) {
          return true
        }
      }
      false
    }
  }
}

///|
fn opt_bexpr_eq(a : BExpr?, b : BExpr?) -> Bool {
  match (a, b) {
    (None, None) => true
    (Some(x), Some(y)) => bexpr_eq(x, y)
    _ => false
  }
}

///|
fn bexpr_array_eq(a : Array[BExpr], b : Array[BExpr]) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i in 0..<a.length() {
    if !bexpr_eq(a[i], b[i]) {
      return false
    }
  }
  true
}

///|
fn bound_sort_array_eq(
  a : Array[BoundSortItem],
  b : Array[BoundSortItem],
) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i in 0..<a.length() {
    if a[i].asc != b[i].asc || !bexpr_eq(a[i].expr, b[i].expr) {
      return false
    }
  }
  true
}

///|
fn BindCtx::make_window_col(
  self : BindCtx,
  expr : @sql.Expr,
  func : @sql.WindowFunc,
  barg : BExpr?,
  bpart : Array[BExpr],
  bord : Array[BoundSortItem],
  frame : @sql.WindowFrame?,
  specs : Array[WindowSpec],
  window_cols : Array[ColMeta],
  col_types : Map[ColId, @types.DataType],
) -> BExpr raise @types.SqlOptError {
  if frame is Some(_) && func is (RowNumber | Rank | DenseRank) {
    raise @types.BindError(
      func.label() + " does not support an explicit window frame",
    )
  }
  if frame is Some(Range(lo, hi)) &&
    bord.length() != 1 &&
    (lo is (Preceding(_) | Following(_)) || hi is (Preceding(_) | Following(_))) {
    raise @types.BindError(
      "RANGE with an offset requires exactly one ORDER BY expression",
    )
  }
  // Retain explicit syntax in the AST, but share the default cumulative plan.
  let frame = match frame {
    Some(Range(UnboundedPreceding, CurrentRow)) => None
    _ => frame
  }
  for existing in specs {
    if existing.func == func &&
      existing.frame == frame &&
      opt_bexpr_eq(existing.arg, barg) &&
      bexpr_array_eq(existing.partition_by, bpart) &&
      bound_sort_array_eq(existing.order_by, bord) {
      return Col(existing.out_col)
    }
  }
  let out_type : @types.DataType = match func {
    RowNumber | Rank | DenseRank | Count | CountStar => TInt
    Avg => TFloat
    Sum =>
      match barg {
        Some(ba) => infer_expr_type(ba, col_types)
        None => TFloat
      }
  }
  let label = expr.format()
  let wcid = self.alloc_col(-1, label)
  col_types[wcid] = out_type
  specs.push({
    out_col: wcid,
    func,
    arg: barg,
    partition_by: bpart,
    order_by: bord,
    frame,
  })
  window_cols.push({
    col_id: wcid,
    rel_id: -1,
    table_alias: "",
    base_table: "",
    base_col: "",
    name: label,
    col_type: out_type,
    nullable: true,
  })
  Col(wcid)
}

///|
fn BindCtx::bind_expr_with_windows(
  self : BindCtx,
  expr : @sql.Expr,
  scope : Scope,
  col_types : Map[ColId, @types.DataType],
  specs : Array[WindowSpec],
  window_cols : Array[ColMeta],
) -> BExpr raise @types.SqlOptError {
  match expr {
    Window(func~, arg~, partition_by~, order_by~, frame~) => {
      match arg {
        Some(a) => {
          if expr_contains_window(a) {
            raise @types.BindError("Window functions cannot be nested")
          }
          if expr_contains_agg(a) {
            raise @types.BindError(
              "Window functions are not supported with GROUP BY or aggregates",
            )
          }
        }
        None => ()
      }
      for p in partition_by {
        if expr_contains_window(p) {
          raise @types.BindError("Window functions cannot be nested")
        }
        if expr_contains_agg(p) {
          raise @types.BindError(
            "Window functions are not supported with GROUP BY or aggregates",
          )
        }
      }
      for ob in order_by {
        if expr_contains_window(ob.expr) {
          raise @types.BindError("Window functions cannot be nested")
        }
        if expr_contains_agg(ob.expr) {
          raise @types.BindError(
            "Window functions are not supported with GROUP BY or aggregates",
          )
        }
      }
      let barg : BExpr? = match arg {
        Some(a) => Some(self.bind_expr(a, scope, col_types))
        None => None
      }
      let bpart : Array[BExpr] = []
      for p in partition_by {
        bpart.push(self.bind_expr(p, scope, col_types))
      }
      let bord : Array[BoundSortItem] = []
      for ob in order_by {
        bord.push({
          expr: self.bind_expr(ob.expr, scope, col_types),
          asc: ob.asc,
        })
      }
      self.make_window_col(
        expr, func, barg, bpart, bord, frame, specs, window_cols, col_types,
      )
    }
    Unary(op~, e) =>
      Unary(
        op~,
        self.bind_expr_with_windows(e, scope, col_types, specs, window_cols),
      )
    Binary(op~, l, r) =>
      Binary(
        op~,
        self.bind_expr_with_windows(l, scope, col_types, specs, window_cols),
        self.bind_expr_with_windows(r, scope, col_types, specs, window_cols),
      )
    Between(expr=e, negated~, low~, high~) => {
      let be = self.bind_expr_with_windows(
        e, scope, col_types, specs, window_cols,
      )
      let blow = self.bind_expr_with_windows(
        low, scope, col_types, specs, window_cols,
      )
      let bhigh = self.bind_expr_with_windows(
        high, scope, col_types, specs, window_cols,
      )
      let range = BExpr::Binary(
        op=And,
        Binary(op=Ge, be, blow),
        Binary(op=Le, be, bhigh),
      )
      if negated {
        Unary(op=Not, range)
      } else {
        range
      }
    }
    InList(expr=e, negated~, list~) => {
      let be = self.bind_expr_with_windows(
        e, scope, col_types, specs, window_cols,
      )
      let blist : Array[BExpr] = []
      for item in list {
        blist.push(
          self.bind_expr_with_windows(
            item, scope, col_types, specs, window_cols,
          ),
        )
      }
      InList(expr=be, negated~, list=blist)
    }
    CaseWhen(branches~, else_expr~) => {
      let bbs : Array[(BExpr, BExpr)] = []
      for b in branches {
        bbs.push(
          (
            self.bind_expr_with_windows(
              b.0,
              scope,
              col_types,
              specs,
              window_cols,
            ),
            self.bind_expr_with_windows(
              b.1,
              scope,
              col_types,
              specs,
              window_cols,
            ),
          ),
        )
      }
      let bel = match else_expr {
        Some(el) =>
          Some(
            self.bind_expr_with_windows(
              el, scope, col_types, specs, window_cols,
            ),
          )
        None => None
      }
      CaseWhen(branches=bbs, else_expr=bel)
    }
    Coalesce(args) => {
      let bargs : Array[BExpr] = []
      for a in args {
        bargs.push(
          self.bind_expr_with_windows(a, scope, col_types, specs, window_cols),
        )
      }
      Coalesce(bargs)
    }
    _ => self.bind_expr(expr, scope, col_types)
  }
}

///|
/// Collect explicit SELECT-list aliases (first occurrence wins, SQLite semantics)
/// for `GROUP BY` alias resolution.
fn collect_projection_aliases(
  projections : Array[@sql.SelectItem],
) -> Map[String, @sql.Expr] {
  let aliases : Map[String, @sql.Expr] = Map([])
  for item in projections {
    match item {
      ExprItem(expr~, item_alias=Some(a)) => {
        let key = a.to_lower()
        if !aliases.contains(key) {
          aliases[key] = expr
        }
      }
      _ => ()
    }
  }
  aliases
}

///|
/// Replace unqualified `GROUP BY` identifiers that are not input columns with
/// their SELECT-list alias expressions (SQLite resolves input columns first).
fn substitute_group_aliases(
  expr : @sql.Expr,
  aliases : Map[String, @sql.Expr],
  input_cols : Map[String, Bool],
) -> @sql.Expr {
  match expr {
    ColRef(table=None, name~) => {
      let key = name.to_lower()
      if !input_cols.contains(key) {
        match aliases.get(key) {
          Some(ast) => ast
          None => expr
        }
      } else {
        expr
      }
    }
    Unary(op~, e) =>
      Unary(op~, substitute_group_aliases(e, aliases, input_cols))
    Binary(op~, l, r) =>
      Binary(
        op~,
        substitute_group_aliases(l, aliases, input_cols),
        substitute_group_aliases(r, aliases, input_cols),
      )
    Between(expr=e, negated~, low~, high~) =>
      Between(
        expr=substitute_group_aliases(e, aliases, input_cols),
        negated~,
        low=substitute_group_aliases(low, aliases, input_cols),
        high=substitute_group_aliases(high, aliases, input_cols),
      )
    InList(expr=e, negated~, list~) => {
      let nlist : Array[@sql.Expr] = []
      for item in list {
        nlist.push(substitute_group_aliases(item, aliases, input_cols))
      }
      InList(
        expr=substitute_group_aliases(e, aliases, input_cols),
        negated~,
        list=nlist,
      )
    }
    InSubquery(expr=e, negated~, query~) =>
      InSubquery(
        expr=substitute_group_aliases(e, aliases, input_cols),
        negated~,
        query~,
      )
    CaseWhen(branches~, else_expr~) => {
      let nbranches : Array[(@sql.Expr, @sql.Expr)] = []
      for b in branches {
        nbranches.push(
          (
            substitute_group_aliases(b.0, aliases, input_cols),
            substitute_group_aliases(b.1, aliases, input_cols),
          ),
        )
      }
      let nelse : @sql.Expr? = match else_expr {
        Some(el) => Some(substitute_group_aliases(el, aliases, input_cols))
        None => None
      }
      CaseWhen(branches=nbranches, else_expr=nelse)
    }
    Coalesce(args) => {
      let nargs : Array[@sql.Expr] = []
      for a in args {
        nargs.push(substitute_group_aliases(a, aliases, input_cols))
      }
      Coalesce(nargs)
    }
    _ => expr
  }
}

///|
/// Bind an expression in post-aggregation context (`SELECT`, `HAVING`, `ORDER BY`),
/// lifting `Agg(...)` nodes into `aggs` and matching `GROUP BY` expressions.
fn BindCtx::bind_agg_expr(
  self : BindCtx,
  expr : @sql.Expr,
  pre_scope : Scope,
  group_entries : Array[(ColId, BExpr, @sql.Expr)],
  aggs : Array[AggSpec],
  agg_out_cols : Array[ColMeta],
  select_aliases : Map[String, BExpr],
  col_types : Map[ColId, @types.DataType],
  window_ctx~ : (Array[WindowSpec], Array[ColMeta])? = None,
) -> BExpr raise @types.SqlOptError {
  // First check if `expr` is an unqualified alias from SELECT (e.g. in HAVING/ORDER BY)
  match expr {
    ColRef(table=None, name~) =>
      match select_aliases.get(name.to_lower()) {
        Some(bound_alias) => return bound_alias
        None => ()
      }
    _ => ()
  }
  // Check if `expr` is an `Agg(...)` node
  match expr {
    Agg(func~, distinct~, arg~) => {
      match arg {
        Some(a) =>
          if expr_contains_window(a) {
            raise @types.BindError("Window functions cannot be nested")
          }
        None => ()
      }
      let barg : BExpr? = match arg {
        Some(a) => Some(self.bind_expr(a, pre_scope, col_types))
        None => None
      }
      // Deduplicate identical AggSpecs
      for existing in aggs {
        if existing.func == func && existing.distinct == distinct {
          let same_arg = match (existing.arg, barg) {
            (None, None) => true
            (Some(ea), Some(ba)) => bexpr_eq(ea, ba)
            _ => false
          }
          if same_arg {
            return Col(existing.out_col)
          }
        }
      }
      let out_type : @types.DataType = match (func, barg) {
        (CountStar | Count, _) => TInt
        (Avg, _) => TFloat
        (Sum | Min | Max, Some(ba)) => infer_expr_type(ba, col_types)
        _ => TFloat
      }
      let label = expr.format()
      let out_cid = self.alloc_col(-1, label)
      col_types[out_cid] = out_type
      aggs.push({ out_col: out_cid, func, distinct, arg: barg, out_type, })
      agg_out_cols.push({
        col_id: out_cid,
        rel_id: -1,
        table_alias: "",
        base_table: "",
        base_col: "",
        name: label,
        col_type: out_type,
        nullable: func != CountStar && func != Count,
      })
      return Col(out_cid)
    }
    Window(func~, arg~, partition_by~, order_by~, frame~) =>
      match window_ctx {
        Some((specs, window_cols)) => {
          match arg {
            Some(a) =>
              if expr_contains_window(a) {
                raise @types.BindError("Window functions cannot be nested")
              }
            None => ()
          }
          for p in partition_by {
            if expr_contains_window(p) {
              raise @types.BindError("Window functions cannot be nested")
            }
          }
          for ob in order_by {
            if expr_contains_window(ob.expr) {
              raise @types.BindError("Window functions cannot be nested")
            }
          }
          let barg : BExpr? = match arg {
            Some(a) =>
              Some(
                self.bind_agg_expr(
                  a, pre_scope, group_entries, aggs, agg_out_cols, select_aliases,
                  col_types,
                ),
              )
            None => None
          }
          let bpart : Array[BExpr] = []
          for p in partition_by {
            bpart.push(
              self.bind_agg_expr(
                p, pre_scope, group_entries, aggs, agg_out_cols, select_aliases,
                col_types,
              ),
            )
          }
          let bord : Array[BoundSortItem] = []
          for ob in order_by {
            bord.push({
              expr: self.bind_agg_expr(
                ob.expr,
                pre_scope,
                group_entries,
                aggs,
                agg_out_cols,
                select_aliases,
                col_types,
              ),
              asc: ob.asc,
            })
          }
          return self.make_window_col(
            expr, func, barg, bpart, bord, frame, specs, window_cols, col_types,
          )
        }
        None =>
          raise @types.BindError(
            "Window functions are not supported with GROUP BY or aggregates",
          )
      }
    _ => ()
  }
  // If `expr` contains no nested `Agg`, try resolving a SELECT alias or pre_scope group key!
  if !expr_contains_agg(expr) {
    match expr {
      ColRef(table=None, name~) => {
        let lower = name.to_lower()
        let in_pre = pre_scope.cols.any(fn(c) { c.name.to_lower() == lower })
        if !in_pre {
          match select_aliases.get(lower) {
            Some(aliased) => return aliased
            None => ()
          }
        }
      }
      _ => ()
    }
    let bound_opt : BExpr? = Some(self.bind_expr(expr, pre_scope, col_types)) catch {
      _ => None
    }
    match bound_opt {
      Some(bound_pre) => {
        for g in group_entries {
          if bexpr_eq(g.1, bound_pre) {
            return Col(g.0)
          }
        }
        // Literal/outer-only expressions are valid in post-agg without being in GROUP BY
        let ref_cols : Map[ColId, Bool] = Map([])
        collect_col_ids(bound_pre, ref_cols)
        if ref_cols.is_empty() {
          return bound_pre
        }
      }
      None => ()
    }
  }
  // Otherwise recursively rewrite compound expressions (e.g. `SUM(x) / COUNT(*)`, `g + 1`)
  match expr {
    Lit(v) => Lit(v)
    Unary(op~, e) =>
      Unary(
        op~,
        self.bind_agg_expr(
          e,
          pre_scope,
          group_entries,
          aggs,
          agg_out_cols,
          select_aliases,
          col_types,
          window_ctx~,
        ),
      )
    Binary(op~, l, r) =>
      Binary(
        op~,
        self.bind_agg_expr(
          l,
          pre_scope,
          group_entries,
          aggs,
          agg_out_cols,
          select_aliases,
          col_types,
          window_ctx~,
        ),
        self.bind_agg_expr(
          r,
          pre_scope,
          group_entries,
          aggs,
          agg_out_cols,
          select_aliases,
          col_types,
          window_ctx~,
        ),
      )
    Between(expr=e, negated~, low~, high~) => {
      let be = self.bind_agg_expr(
        e,
        pre_scope,
        group_entries,
        aggs,
        agg_out_cols,
        select_aliases,
        col_types,
        window_ctx~,
      )
      let blow = self.bind_agg_expr(
        low,
        pre_scope,
        group_entries,
        aggs,
        agg_out_cols,
        select_aliases,
        col_types,
        window_ctx~,
      )
      let bhigh = self.bind_agg_expr(
        high,
        pre_scope,
        group_entries,
        aggs,
        agg_out_cols,
        select_aliases,
        col_types,
        window_ctx~,
      )
      let range = BExpr::Binary(
        op=And,
        Binary(op=Ge, be, blow),
        Binary(op=Le, be, bhigh),
      )
      if negated {
        Unary(op=Not, range)
      } else {
        range
      }
    }
    InList(expr=e, negated~, list~) => {
      let be = self.bind_agg_expr(
        e,
        pre_scope,
        group_entries,
        aggs,
        agg_out_cols,
        select_aliases,
        col_types,
        window_ctx~,
      )
      let blist : Array[BExpr] = []
      for item in list {
        blist.push(
          self.bind_agg_expr(
            item,
            pre_scope,
            group_entries,
            aggs,
            agg_out_cols,
            select_aliases,
            col_types,
            window_ctx~,
          ),
        )
      }
      InList(expr=be, negated~, list=blist)
    }
    CaseWhen(branches~, else_expr~) => {
      let bbs : Array[(BExpr, BExpr)] = []
      for b in branches {
        bbs.push(
          (
            self.bind_agg_expr(
              b.0,
              pre_scope,
              group_entries,
              aggs,
              agg_out_cols,
              select_aliases,
              col_types,
              window_ctx~,
            ),
            self.bind_agg_expr(
              b.1,
              pre_scope,
              group_entries,
              aggs,
              agg_out_cols,
              select_aliases,
              col_types,
              window_ctx~,
            ),
          ),
        )
      }
      let bel = match else_expr {
        Some(el) =>
          Some(
            self.bind_agg_expr(
              el,
              pre_scope,
              group_entries,
              aggs,
              agg_out_cols,
              select_aliases,
              col_types,
              window_ctx~,
            ),
          )
        None => None
      }
      CaseWhen(branches=bbs, else_expr=bel)
    }
    Coalesce(args) => {
      if args.length() > 1 {
        for plen in 1..<args.length() {
          let prefix_args : Array[@sql.Expr] = []
          for i in 0..<plen {
            prefix_args.push(args[i])
          }
          let prefix_expr : @sql.Expr = @sql.Coalesce(prefix_args)
          let bound_opt : BExpr? = Some(
            self.bind_expr(prefix_expr, pre_scope, col_types),
          ) catch {
            _ => None
          }
          match bound_opt {
            Some(bp) =>
              for g in group_entries {
                if bexpr_eq(g.1, bp) {
                  let bargs : Array[BExpr] = [Col(g.0)]
                  for i in plen..<args.length() {
                    bargs.push(
                      self.bind_agg_expr(
                        args[i],
                        pre_scope,
                        group_entries,
                        aggs,
                        agg_out_cols,
                        select_aliases,
                        col_types,
                      ),
                    )
                  }
                  return Coalesce(bargs)
                }
              }
            None => ()
          }
        }
      }
      let bargs : Array[BExpr] = []
      for a in args {
        bargs.push(
          self.bind_agg_expr(
            a,
            pre_scope,
            group_entries,
            aggs,
            agg_out_cols,
            select_aliases,
            col_types,
            window_ctx~,
          ),
        )
      }
      Coalesce(bargs)
    }
    ColRef(table=None, name~) =>
      match select_aliases.get(name.to_lower()) {
        Some(aliased) => aliased
        None =>
          raise @types.BindError(
            "Column '" +
            expr.format() +
            "' must appear in GROUP BY or inside an aggregate function",
          )
      }
    ColRef(..) =>
      raise @types.BindError(
        "Column '" +
        expr.format() +
        "' must appear in GROUP BY or inside an aggregate function",
      )
    Window(..) =>
      raise @types.BindError(
        "Window functions are not supported with GROUP BY or aggregates",
      )
    InSubquery(..) | Exists(..) | Agg(..) =>
      raise @types.BindError("Unsupported expression in post-aggregate clause")
  }
}

///|
fn BindCtx::bind_set_op_plan(
  self : BindCtx,
  sel : @sql.SelectStmt,
  outer_scope : Scope?,
  col_types : Map[ColId, @types.DataType],
) -> (LogicalPlan, Array[String]) raise @types.SqlOptError {
  let first_core : @sql.SelectStmt = {
    ..sel,
    order_by: [],
    limit: None,
    offset: None,
    set_ops: [],
  }
  let first = self.bind_select_internal(first_core, outer_scope, col_types)
  let arity = first.1.length()
  let branches : Array[(@sql.SetOpKind, LogicalPlan)] = []
  for branch in sel.set_ops {
    let branch_core : @sql.SelectStmt = {
      ..branch.select,
      ctes: sel.ctes,
      order_by: [],
      limit: None,
      offset: None,
      set_ops: [],
    }
    let b = self.bind_select_internal(branch_core, outer_scope, col_types)
    if b.1.length() != arity {
      raise @types.BindError(
        "SELECTs to the left and right of " +
        branch.op.label() +
        " do not have the same number of result columns",
      )
    }
    branches.push((branch.op, b.0))
  }
  let out_cols : Array[ColMeta] = []
  for c in first.0.schema() {
    out_cols.push(c)
  }
  let mut plan : LogicalPlan = LSetOp(first=first.0, ops=branches, out_cols~)
  if sel.order_by.length() > 0 {
    let items : Array[BoundSortItem] = []
    for ob in sel.order_by {
      let idx = resolve_set_op_order_col(ob.expr, first.1)
      items.push({ expr: Col(out_cols[idx].col_id), asc: ob.asc, })
    }
    plan = LSort(input=plan, items~, out_cols=plan.schema().copy())
  }
  let off = match sel.offset {
    Some(o) => if o < 0 { 0 } else { o }
    None => 0
  }
  let lim = normalize_limit(sel.limit)
  if lim is Some(_) || off > 0 {
    plan = LLimit(
      input=plan,
      limit=lim,
      offset=off,
      out_cols=plan.schema().copy(),
    )
  }
  (plan, first.1)
}

///|
fn BindCtx::bind_select_internal(
  self : BindCtx,
  sel : @sql.SelectStmt,
  outer_scope : Scope?,
  col_types : Map[ColId, @types.DataType],
) -> (LogicalPlan, Array[String]) raise @types.SqlOptError {
  if sel.from.length() == 0 {
    for item in sel.projections {
      match item {
        Wildcard | TableWildcard(_) =>
          raise @types.BindError("SELECT * requires a FROM clause")
        _ => ()
      }
    }
  }
  let saved_ctes = self.ctes
  let saved_resolving : Map[String, Bool] = Map([])
  if sel.ctes.length() > 0 {
    let next_ctes : Map[String, @sql.CteDef] = Map([])
    for k, v in self.ctes {
      next_ctes[k] = v
    }
    let seen_ctes : Map[String, Bool] = Map([])
    for cte in sel.ctes {
      let ln = cte.name.to_lower()
      if seen_ctes.contains(ln) {
        raise @types.BindError("duplicate WITH table name: " + cte.name)
      }
      seen_ctes[ln] = true
      match self.resolving.get(ln) {
        Some(v) => saved_resolving[ln] = v
        None => ()
      }
      self.resolving[ln] = false
      next_ctes[ln] = cte
    }
    self.ctes = next_ctes
  }
  if sel.set_ops.length() > 0 {
    raise @types.BindError(
      "Compound SELECT (UNION/INTERSECT/EXCEPT) is only supported at the top level",
    )
  }
  // 1. Bind FROM clause (comma-separated tables become explicit Cross/Inner joins)
  let mut plan : LogicalPlan = if sel.from.length() == 0 {
    LSingleRow(out_cols=[])
  } else {
    let mut acc = self.bind_table_ref(sel.from[0], outer_scope, col_types)
    for i in 1..<sel.from.length() {
      let right = self.bind_table_ref(sel.from[i], outer_scope, col_types)
      let out_cols : Array[ColMeta] = []
      for c in acc.schema() {
        out_cols.push(c)
      }
      for c in right.schema() {
        out_cols.push(c)
      }
      acc = LJoin(left=acc, right~, kind=Cross, cond=None, out_cols~)
    }
    acc
  }
  register_schema_types(plan.schema(), col_types)
  let visible_plan_cols : Array[ColMeta] = if self.hidden_cols.is_empty() {
    plan.schema()
  } else {
    let vc : Array[ColMeta] = []
    for c in plan.schema() {
      if !self.hidden_cols.contains(c.col_id) {
        vc.push(c)
      }
    }
    vc
  }
  let qualified_plan_cols : Array[ColMeta] = if self.not_qualified.is_empty() {
    plan.schema()
  } else {
    let qc : Array[ColMeta] = []
    for c in plan.schema() {
      if !self.not_qualified.contains(c.col_id) {
        qc.push(c)
      }
    }
    qc
  }
  let base_scope : Scope = {
    cols: visible_plan_cols,
    qualified_cols: qualified_plan_cols,
    outer: outer_scope,
    aliases: {},
  }

  // 2. Bind WHERE clause
  match sel.where_clause {
    Some(w) => {
      let bw = self.bind_expr(w, base_scope, col_types)
      plan = LFilter(input=plan, pred=bw, out_cols=plan.schema().copy())
    }
    None => ()
  }

  // 3. Detect whether query is aggregated (`GROUP BY` or `Agg` in SELECT/HAVING/ORDER BY)
  match sel.having {
    Some(h) =>
      if expr_contains_window(h) {
        raise @types.BindError(
          "Window functions are not allowed in WHERE, JOIN ON, GROUP BY, or HAVING",
        )
      }
    None => ()
  }
  for gb in sel.group_by {
    if expr_contains_window(gb) {
      raise @types.BindError(
        "Window functions are not allowed in WHERE, JOIN ON, GROUP BY, or HAVING",
      )
    }
  }
  let mut is_agg = sel.group_by.length() > 0
  if !is_agg {
    for item in sel.projections {
      match item {
        ExprItem(expr~, ..) => if expr_contains_agg(expr) { is_agg = true }
        _ => ()
      }
    }
  }
  if !is_agg {
    match sel.having {
      Some(h) => if expr_contains_agg(h) { is_agg = true }
      None => ()
    }
  }
  if !is_agg {
    for ob in sel.order_by {
      if expr_contains_agg(ob.expr) {
        is_agg = true
      }
    }
  }

  let proj_exprs : Array[(ColId, BExpr)] = []
  let proj_cols : Array[ColMeta] = []
  let out_names : Array[String] = []

  if is_agg {
    let group_entries : Array[(ColId, BExpr, @sql.Expr)] = []
    let group_keys : Array[(ColId, BExpr)] = []
    let agg_out_cols : Array[ColMeta] = []
    let group_alias_ast = collect_projection_aliases(sel.projections)
    let input_col_names : Map[String, Bool] = Map([])
    for c in base_scope.cols {
      input_col_names[c.name.to_lower()] = true
    }
    for ge in sel.group_by {
      let resolved_ge : @sql.Expr = match ge {
        Lit(Int(n)) =>
          if n >= 1 && n <= sel.projections.length() {
            match sel.projections[n - 1] {
              Wildcard | TableWildcard(_) =>
                raise @types.BindError(
                  "SELECT * is not allowed with GROUP BY / aggregates",
                )
              ExprItem(expr~, ..) => expr
            }
          } else {
            raise @types.BindError(
              "GROUP BY term out of range: " + n.to_string(),
            )
          }
        _ => substitute_group_aliases(ge, group_alias_ast, input_col_names)
      }
      if expr_contains_window(resolved_ge) {
        raise @types.BindError(
          "Window functions are not allowed in WHERE, JOIN ON, GROUP BY, or HAVING",
        )
      }
      if expr_contains_agg(resolved_ge) {
        raise @types.BindError(
          "Aggregate functions are not allowed in GROUP BY",
        )
      }
      let bge = self.bind_expr(resolved_ge, base_scope, col_types)
      let gtype = infer_expr_type(bge, col_types)
      let gname = resolved_ge.format()
      let gcid = self.alloc_col(-1, gname)
      col_types[gcid] = gtype
      group_entries.push((gcid, bge, resolved_ge))
      group_keys.push((gcid, bge))
      agg_out_cols.push({
        col_id: gcid,
        rel_id: -1,
        table_alias: "",
        base_table: "",
        base_col: "",
        name: gname,
        col_type: gtype,
        nullable: true,
      })
    }
    let aggs : Array[AggSpec] = []
    let select_aliases : Map[String, BExpr] = Map([])
    let window_specs : Array[WindowSpec] = []
    let window_cols : Array[ColMeta] = []
    let bound_proj_items : Array[(BExpr, String)] = []
    for item in sel.projections {
      match item {
        Wildcard | TableWildcard(_) =>
          raise @types.BindError(
            "SELECT * is not allowed with GROUP BY / aggregates",
          )
        ExprItem(expr~, item_alias~) => {
          let be = self.bind_agg_expr(
            expr,
            base_scope,
            group_entries,
            aggs,
            agg_out_cols,
            select_aliases,
            col_types,
            window_ctx=Some((window_specs, window_cols)),
          )
          let out_label = match item_alias {
            Some(a) => {
              let key = a.to_lower()
              if !select_aliases.contains(key) {
                select_aliases[key] = be
              }
              a
            }
            None =>
              match expr {
                ColRef(name~, ..) => name
                _ => expr.format()
              }
          }
          bound_proj_items.push((be, out_label))
        }
      }
    }
    let bound_having : BExpr? = match sel.having {
      Some(h) =>
        Some(
          self.bind_agg_expr(
            h, base_scope, group_entries, aggs, agg_out_cols, select_aliases, col_types,
          ),
        )
      None => None
    }
    let bound_orders : Array[BoundSortItem] = []
    for ob in sel.order_by {
      let boe = match ob.expr {
        Lit(Int(n)) =>
          if n >= 1 && n <= bound_proj_items.length() {
            bound_proj_items[n - 1].0
          } else {
            raise @types.BindError(
              "ORDER BY term out of range: " + n.to_string(),
            )
          }
        _ =>
          self.bind_agg_expr(
            ob.expr,
            base_scope,
            group_entries,
            aggs,
            agg_out_cols,
            select_aliases,
            col_types,
            window_ctx=Some((window_specs, window_cols)),
          )
      }
      bound_orders.push({ expr: boe, asc: ob.asc, })
    }
    plan = LAggregate(
      input=plan,
      group_keys~,
      aggs~,
      out_cols=agg_out_cols.copy(),
    )
    match bound_having {
      Some(bh) =>
        plan = LFilter(input=plan, pred=bh, out_cols=plan.schema().copy())
      None => ()
    }
    if window_specs.length() > 0 {
      let win_out_cols = plan.schema().copy()
      for c in window_cols {
        win_out_cols.push(c)
      }
      plan = LWindow(input=plan, specs=window_specs, out_cols=win_out_cols)
    }
    if bound_orders.length() > 0 {
      plan = LSort(
        input=plan,
        items=bound_orders,
        out_cols=plan.schema().copy(),
      )
    }
    for pair in bound_proj_items {
      let ptype = infer_expr_type(pair.0, col_types)
      let pcid = self.alloc_col(-1, pair.1)
      col_types[pcid] = ptype
      proj_exprs.push((pcid, pair.0))
      proj_cols.push({
        col_id: pcid,
        rel_id: -1,
        table_alias: "",
        base_table: "",
        base_col: "",
        name: pair.1.to_lower(),
        col_type: ptype,
        nullable: true,
      })
      out_names.push(pair.1)
    }
    plan = LProject(input=plan, exprs=proj_exprs, out_cols=proj_cols)
  } else {
    // Non-aggregated SELECT
    match sel.having {
      Some(h) => {
        let bh = self.bind_expr(h, base_scope, col_types)
        plan = LFilter(input=plan, pred=bh, out_cols=plan.schema().copy())
      }
      None => ()
    }
    let select_aliases : Map[String, BExpr] = Map([])
    let raw_projs : Array[(BExpr, String, Int32)] = []
    let window_specs : Array[WindowSpec] = []
    let window_cols : Array[ColMeta] = []
    for item in sel.projections {
      match item {
        Wildcard =>
          for c in plan.schema() {
            if !self.hidden_cols.contains(c.col_id) {
              raw_projs.push((Col(c.col_id), c.name, c.rel_id))
            }
          }
        TableWildcard(tname) => {
          let target = tname.to_lower()
          let mut found = false
          for c in plan.schema() {
            if c.table_alias == target && !self.raw_hidden.contains(c.col_id) {
              raw_projs.push((Col(c.col_id), c.name, c.rel_id))
              found = true
            }
          }
          if !found {
            raise @types.BindError("Unknown table alias in wildcard: " + tname)
          }
        }
        ExprItem(expr~, item_alias~) => {
          let be = self.bind_expr_with_windows(
            expr, base_scope, col_types, window_specs, window_cols,
          )
          let out_label = match item_alias {
            Some(a) => {
              let key = a.to_lower()
              if !select_aliases.contains(key) {
                select_aliases[key] = be
              }
              a
            }
            None =>
              match expr {
                ColRef(name~, ..) => name
                _ => expr.format()
              }
          }
          let rid = match be {
            Col(cid) =>
              match self.col_to_rel.get(cid) {
                Some(r) => r
                None => -1
              }
            _ => -1
          }
          raw_projs.push((be, out_label, rid))
        }
      }
    }
    let bound_orders : Array[BoundSortItem] = []
    if sel.order_by.length() > 0 {
      let order_scope : Scope = { ..base_scope, aliases: select_aliases, }
      for ob in sel.order_by {
        let boe = match ob.expr {
          Lit(Int(n)) =>
            if n >= 1 && n <= raw_projs.length() {
              raw_projs[n - 1].0
            } else {
              raise @types.BindError(
                "ORDER BY term out of range: " + n.to_string(),
              )
            }
          _ =>
            self.bind_expr_with_windows(
              ob.expr,
              order_scope,
              col_types,
              window_specs,
              window_cols,
            )
        }
        bound_orders.push({ expr: boe, asc: ob.asc, })
      }
      if window_specs.length() > 0 {
        let win_out_cols = plan.schema().copy()
        for c in window_cols {
          win_out_cols.push(c)
        }
        plan = LWindow(input=plan, specs=window_specs, out_cols=win_out_cols)
      }
      plan = LSort(
        input=plan,
        items=bound_orders,
        out_cols=plan.schema().copy(),
      )
    } else if window_specs.length() > 0 {
      let win_out_cols = plan.schema().copy()
      for c in window_cols {
        win_out_cols.push(c)
      }
      plan = LWindow(input=plan, specs=window_specs, out_cols=win_out_cols)
    }
    for triple in raw_projs {
      let (be, label, rid) = triple
      let ptype = infer_expr_type(be, col_types)
      // Preserve ColId when projecting a bare column without collision so downstream
      // parent queries & optimizers can trace base column statistics!
      let mut reuse_meta : ColMeta? = None
      match be {
        Col(cid) => {
          let mut already_used = false
          for existing in proj_cols {
            if existing.col_id == cid {
              already_used = true
            }
          }
          if !already_used {
            for c in plan.schema() {
              if c.col_id == cid {
                reuse_meta = Some({ ..c, name: label.to_lower(), })
              }
            }
          }
        }
        _ => ()
      }
      match reuse_meta {
        Some(m) => {
          proj_exprs.push((m.col_id, Col(m.col_id)))
          proj_cols.push(m)
        }
        None => {
          let pcid = self.alloc_col(rid, label)
          col_types[pcid] = ptype
          proj_exprs.push((pcid, be))
          proj_cols.push({
            col_id: pcid,
            rel_id: rid,
            table_alias: "",
            base_table: "",
            base_col: "",
            name: label.to_lower(),
            col_type: ptype,
            nullable: true,
          })
        }
      }
      out_names.push(label)
    }
    plan = LProject(input=plan, exprs=proj_exprs, out_cols=proj_cols)
  }

  if sel.distinct {
    plan = LDistinct(input=plan, out_cols=plan.schema().copy())
  }
  let off = match sel.offset {
    Some(o) => if o < 0 { 0 } else { o }
    None => 0
  }
  let lim = normalize_limit(sel.limit)
  if lim is Some(_) || off > 0 {
    plan = LLimit(
      input=plan,
      limit=lim,
      offset=off,
      out_cols=plan.schema().copy(),
    )
  }
  if sel.ctes.length() > 0 {
    self.ctes = saved_ctes
    for k, v in saved_resolving {
      self.resolving[k] = v
    }
  }
  (plan, out_names)
}

///|
/// Bind a parsed `SelectStmt` against `Catalog` into a `BoundQuery`.
pub fn bind_select(
  catalog : @types.Catalog,
  sel : @sql.SelectStmt,
) -> BoundQuery raise @types.SqlOptError {
  let ctx : BindCtx = {
    catalog,
    next_col_id: 0,
    next_rel_id: 0,
    col_names: {},
    col_to_rel: {},
    hidden_cols: {},
    raw_hidden: {},
    not_qualified: {},
    ctes: {},
    resolving: {},
    cte_depth: 0,
    cte_expansions: 0,
    resolving_views: {},
    view_depth: 0,
    view_expansions: 0,
  }
  let col_types : Map[ColId, @types.DataType] = Map([])
  let (logical, out_names) = if sel.set_ops.length() > 0 {
    ctx.bind_set_op_plan(sel, None, col_types)
  } else {
    ctx.bind_select_internal(sel, None, col_types)
  }
  {
    logical,
    out_names,
    has_order_by: sel.order_by.length() > 0,
    col_names: ctx.col_names,
    col_to_rel: ctx.col_to_rel,
    next_col_id: ctx.next_col_id,
    next_rel_id: ctx.next_rel_id,
  }
}

///|
fn resolve_set_op_order_col(
  expr : @sql.Expr,
  out_names : Array[String],
) -> Int32 raise @types.SqlOptError {
  match expr {
    Lit(Int(n)) =>
      if n >= 1 && n <= out_names.length() {
        n - 1
      } else {
        raise @types.BindError("ORDER BY term out of range: " + n.to_string())
      }
    ColRef(table=None, name~) => {
      let target = name.to_lower()
      for i in 0..<out_names.length() {
        if out_names[i].to_lower() == target {
          return i
        }
      }
      raise @types.BindError(
        "ORDER BY term does not match any column in the result set: " + name,
      )
    }
    _ =>
      raise @types.BindError(
        "ORDER BY term does not match any column in the result set",
      )
  }
}

///|
/// Bind a compound `SELECT` (`UNION [ALL]` / `INTERSECT` / `EXCEPT`) query.
/// Each branch is bound independently and the compound `ORDER BY` is resolved
/// against the leftmost branch's output column names (SQLite semantics).
pub fn bind_set_op_query(
  catalog : @types.Catalog,
  sel : @sql.SelectStmt,
) -> BoundSetOpQuery raise @types.SqlOptError {
  let first_core : @sql.SelectStmt = {
    ..sel,
    order_by: [],
    limit: None,
    offset: None,
    set_ops: [],
  }
  let first = bind_select(catalog, first_core)
  let arity = first.out_names.length()
  let ops : Array[(@sql.SetOpKind, BoundQuery)] = []
  for branch in sel.set_ops {
    let branch_core : @sql.SelectStmt = {
      ..branch.select,
      ctes: sel.ctes,
      order_by: [],
      limit: None,
      offset: None,
      set_ops: [],
    }
    let bq = bind_select(catalog, branch_core)
    if bq.out_names.length() != arity {
      raise @types.BindError(
        "SELECTs to the left and right of " +
        branch.op.label() +
        " do not have the same number of result columns",
      )
    }
    ops.push((branch.op, bq))
  }
  let order_by : Array[SetOpOrderItem] = []
  for ob in sel.order_by {
    let col_idx = resolve_set_op_order_col(ob.expr, first.out_names)
    order_by.push({ col_idx, asc: ob.asc, })
  }
  let off = match sel.offset {
    Some(o) => if o < 0 { 0 } else { o }
    None => 0
  }
  {
    first,
    ops,
    out_names: first.out_names,
    order_by,
    limit: normalize_limit(sel.limit),
    offset: off,
  }
}
