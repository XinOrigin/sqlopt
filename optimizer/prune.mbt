///|
/// Column IDs 0..62 fit in a register. Larger queries use a mutable mask.
/// A traversal owns its mask and must fork it before visiting siblings.
#valtype
priv struct RequiredCols {
  bits : UInt64
  mask : FixedArray[Bool]?
}

///|
fn RequiredCols::new(max_cid : Int32) -> RequiredCols {
  {
    bits: 0UL,
    mask: if max_cid < 63 {
      None
    } else {
      Some(FixedArray::make(max_cid + 1, false))
    },
  }
}

///|
fn RequiredCols::empty_like(self : RequiredCols) -> RequiredCols {
  match self.mask {
    None => { bits: 0UL, mask: None, }
    Some(mask) =>
      { bits: 0UL, mask: Some(FixedArray::make(mask.length(), false)), }
  }
}

///|
fn RequiredCols::fork(self : RequiredCols) -> RequiredCols {
  match self.mask {
    None => self
    Some(mask) => { bits: 0UL, mask: Some(mask.copy()), }
  }
}

///|
fn RequiredCols::contains(self : RequiredCols, cid : @plan.ColId) -> Bool {
  let id = cid.id
  match self.mask {
    None => id >= 0 && id < 63 && (self.bits & (1UL << id)) != 0UL
    Some(mask) => id >= 0 && id < mask.length() && mask[id]
  }
}

///|
fn RequiredCols::add(self : RequiredCols, cid : @plan.ColId) -> RequiredCols {
  let id = cid.id
  match self.mask {
    None if id >= 0 && id < 63 => { bits: self.bits | (1UL << id), mask: None, }
    Some(mask) if id >= 0 && id < mask.length() => {
      mask[id] = true
      self
    }
    _ => self
  }
}

///|
fn RequiredCols::add_expr(
  self : RequiredCols,
  expr : @plan.BExpr,
) -> RequiredCols {
  match self.mask {
    None => { bits: self.bits | expr_col_bits(expr), mask: None, }
    Some(mask) => {
      mark_bexpr_cols_mask(expr, mask)
      self
    }
  }
}

///|
/// The vector engine does its own slot pruning. Record when that would skip
/// an otherwise unreferenced expression whose evaluation can raise an error.
priv struct PruneState {
  mut needs_eager : Bool
}

///|
/// Preserve group keys and window input columns preceding the computed outputs.
/// Drop a slot and its metadata together, sharing unchanged arrays. O0 evaluates
/// all expressions, including unused ones whose errors are observable.
fn[T] PruneState::prune_outputs(
  self : PruneState,
  items : Array[T],
  out_cols : Array[@plan.ColMeta],
  req : RequiredCols,
  may_error : (T) -> Bool,
) -> (Array[T], Array[@plan.ColMeta]) {
  let prefix = out_cols.length() - items.length()
  let mut kept = items
  let mut cols = out_cols
  for i, item in items {
    let col = out_cols[prefix + i]
    let needed = req.contains(col.col_id)
    if needed || may_error(item) {
      if !needed {
        self.needs_eager = true
      }
      if !physical_equal(kept, items) {
        kept.push(item)
        cols.push(col)
      }
    } else if physical_equal(kept, items) {
      kept = items[:i].to_owned()
      cols = out_cols[:prefix + i].to_owned()
    }
  }
  (kept, cols)
}

///|
fn window_may_error(spec : @plan.WindowSpec) -> Bool {
  (spec.arg is Some(a) && bexpr_may_error(a)) ||
  spec.partition_by.any(bexpr_may_error) ||
  spec.order_by.any(item => bexpr_may_error(item.expr))
}

///|
/// Set operators compare whole tuples except for pure UNION ALL. Even there,
/// all branches must agree on the positions they can safely discard.
fn can_drop_set_slot(branch : @plan.LogicalPlan, index : Int32) -> Bool {
  match branch {
    LProject(exprs~, ..) => !bexpr_may_error(exprs[index].1)
    _ => false
  }
}

///|
fn PruneState::prune_plan(
  self : PruneState,
  plan : @plan.LogicalPlan,
  required : RequiredCols,
) -> @plan.LogicalPlan {
  match plan {
    LSingleRow(..) => plan
    LScan(rel_id~, table_name~, table_alias~, pushed_preds~, out_cols~) => {
      let mut req = required
      for pred in pushed_preds {
        req = req.add_expr(pred)
      }
      if out_cols.all(c => req.contains(c.col_id)) {
        return plan
      }
      let cols = out_cols.filter(c => req.contains(c.col_id))
      LScan(rel_id~, table_name~, table_alias~, pushed_preds~, out_cols=cols)
    }
    LFilter(input~, pred~, ..) => {
      let child = self.prune_plan(input, required.add_expr(pred))
      if physical_equal(child, input) {
        plan
      } else {
        LFilter(input=child, pred~, out_cols=child.schema())
      }
    }
    LProject(input~, exprs~, out_cols~) => {
      let (kept, cols) = self.prune_outputs(exprs, out_cols, required, pair => {
        bexpr_may_error(pair.1)
      })
      let mut req = required.empty_like()
      for pair in kept {
        req = req.add_expr(pair.1)
      }
      let child = self.prune_plan(input, req)
      if physical_equal(kept, exprs) && physical_equal(child, input) {
        plan
      } else {
        LProject(input=child, exprs=kept, out_cols=cols)
      }
    }
    LJoin(left~, right~, kind~, cond~, out_cols~) => {
      let req = match cond {
        Some(c) => required.add_expr(c)
        None => required
      }
      let new_left = self.prune_plan(left, req.fork())
      let new_right = self.prune_plan(right, req)
      if physical_equal(new_left, left) && physical_equal(new_right, right) {
        return plan
      }
      let new_out = if kind == Semi || kind == Anti {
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
      let (kept, cols) = self.prune_outputs(aggs, out_cols, required, ag => {
        ag.arg is Some(arg) && bexpr_may_error(arg)
      })
      let mut req = required.empty_like()
      for key in group_keys {
        req = req.add_expr(key.1)
      }
      for ag in kept {
        if ag.arg is Some(arg) {
          req = req.add_expr(arg)
        }
      }
      let child = self.prune_plan(input, req)
      // Even a zero-output aggregate determines cardinality on empty input.
      if physical_equal(kept, aggs) && physical_equal(child, input) {
        plan
      } else {
        LAggregate(input=child, group_keys~, aggs=kept, out_cols=cols)
      }
    }
    LSort(input~, items~, ..) => {
      let mut req = required
      for item in items {
        req = req.add_expr(item.expr)
      }
      let child = self.prune_plan(input, req)
      if physical_equal(child, input) {
        plan
      } else {
        LSort(input=child, items~, out_cols=child.schema())
      }
    }
    LWindow(input~, specs~, out_cols~) => {
      let (kept, cols) = self.prune_outputs(
        specs, out_cols, required, window_may_error,
      )
      let mut req = required
      for spec in kept {
        if spec.arg is Some(arg) {
          req = req.add_expr(arg)
        }
        for p in spec.partition_by {
          req = req.add_expr(p)
        }
        for item in spec.order_by {
          req = req.add_expr(item.expr)
        }
      }
      let child = self.prune_plan(input, req)
      if kept.is_empty() {
        child
      } else if physical_equal(child, input) && physical_equal(kept, specs) {
        plan
      } else {
        LWindow(
          input=child,
          specs=kept,
          out_cols=window_output_schema(child.schema(), cols, kept.length()),
        )
      }
    }
    LDistinct(input~, out_cols~) => {
      let mut req = required.empty_like()
      for col in out_cols {
        req = req.add(col.col_id)
      }
      let child = self.prune_plan(input, req)
      if physical_equal(child, input) {
        plan
      } else {
        LDistinct(input=child, out_cols=child.schema())
      }
    }
    LLimit(input~, limit~, offset~, ..) => {
      let child = self.prune_plan(input, required)
      if physical_equal(child, input) {
        plan
      } else {
        LLimit(input=child, limit~, offset~, out_cols=child.schema())
      }
    }
    LSetOp(first~, ops~, out_cols~) => {
      let union_all = ops.all(pair => pair.0 == UnionAll)
      let positions : Array[Int32] = []
      for i, col in out_cols {
        if !union_all ||
          required.contains(col.col_id) ||
          !can_drop_set_slot(first, i) ||
          ops.any(pair => !can_drop_set_slot(pair.1, i)) {
          positions.push(i)
        }
      }
      fn prune_branch(branch : @plan.LogicalPlan) -> @plan.LogicalPlan {
        let mut req = required.empty_like()
        for i in positions {
          req = req.add(branch.schema()[i].col_id)
        }
        self.prune_plan(branch, req)
      }
      let nf = prune_branch(first)
      let mut changed = !physical_equal(nf, first)
      let nops : Array[(@sql.SetOpKind, @plan.LogicalPlan)] = []
      for (op, branch) in ops {
        let child = prune_branch(branch)
        if !physical_equal(child, branch) {
          changed = true
        }
        nops.push((op, child))
      }
      if !changed {
        plan
      } else {
        let cols = if positions.length() == out_cols.length() {
          out_cols
        } else {
          positions.map(i => out_cols[i])
        }
        LSetOp(first=nf, ops=nops, out_cols=cols)
      }
    }
  }
}

///|
fn PruneState::prune_root(
  self : PruneState,
  plan : @plan.LogicalPlan,
  max_cid : Int32,
) -> @plan.LogicalPlan {
  let mut req = RequiredCols::new(max_cid)
  for col in plan.schema() {
    req = req.add(col.col_id)
  }
  self.prune_plan(plan, req)
}

///|
/// Prune columns while retaining operator dependencies, errors and row counts.
pub fn prune_columns(
  plan : @plan.LogicalPlan,
  required : Map[@plan.ColId, Bool],
) -> @plan.LogicalPlan {
  let self : PruneState = { needs_eager: false, }
  let mut req = RequiredCols::new(scan_max_col_id_plan(plan, 0))
  for cid, needed in required {
    if needed {
      req = req.add(cid)
    }
  }
  self.prune_plan(plan, req)
}
