///|
/// Core SQL data types, ANSI three-valued logic, catalog, and result model.

///|
#derive(@debug.Debug, Eq, Compare, Hash)
pub(all) enum DataType {
  TNull
  TBool
  TInt
  TFloat
  TStr
}

///|
/// Runtime SQL cell value.
#derive(@debug.Debug)
pub(all) enum Value {
  Null
  Bool(Bool)
  Int(Int32)
  Float(Double)
  Str(String)
}

///|
/// ANSI SQL three-valued boolean logic (`TRUE`, `FALSE`, `UNKNOWN`).
#derive(@debug.Debug, Eq)
pub(all) enum TriBool {
  True
  False
  Unknown
}

///|
pub fn TriBool::from_bool(b : Bool) -> TriBool {
  if b {
    True
  } else {
    False
  }
}

///|
pub fn TriBool::is_true(self : TriBool) -> Bool {
  match self {
    True => true
    False | Unknown => false
  }
}

///|
pub fn TriBool::not(self : TriBool) -> TriBool {
  match self {
    True => False
    False => True
    Unknown => Unknown
  }
}

///|
pub fn TriBool::and_(self : TriBool, other : TriBool) -> TriBool {
  match (self, other) {
    (False, _) | (_, False) => False
    (True, True) => True
    _ => Unknown
  }
}

///|
pub fn TriBool::or_(self : TriBool, other : TriBool) -> TriBool {
  match (self, other) {
    (True, _) | (_, True) => True
    (False, False) => False
    _ => Unknown
  }
}

///|
/// Structured errors across parsing, binding, optimization, and execution.
#derive(@debug.Debug, Eq)
pub(all) suberror SqlOptError {
  ParseError(String)
  BindError(String)
  PlanError(String)
  ExecError(String)
}

///|
pub fn SqlOptError::message(self : SqlOptError) -> String {
  match self {
    ParseError(msg) => "ParseError: " + msg
    BindError(msg) => "BindError: " + msg
    PlanError(msg) => "PlanError: " + msg
    ExecError(msg) => "ExecError: " + msg
  }
}

///|
pub impl Show for SqlOptError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
pub fn Value::data_type(self : Value) -> DataType {
  match self {
    Null => TNull
    Bool(_) => TBool
    Int(_) => TInt
    Float(_) => TFloat
    Str(_) => TStr
  }
}

///|
pub fn Value::is_null(self : Value) -> Bool {
  self is Null
}

///|
pub fn Value::as_float(self : Value) -> Double? {
  match self {
    Int(v) => Some(v.to_double())
    Float(v) => Some(v)
    _ => None
  }
}

///|
/// Format a SQL value for human-readable output and canonical comparisons.
pub fn Value::format(self : Value) -> String {
  match self {
    Null => "NULL"
    Bool(true) => "true"
    Bool(false) => "false"
    Int(v) => v.to_string()
    Float(v) => {
      // Round near-integers or fixed 4-decimal canonical string to avoid -0.0 drift
      let clean = if v.abs() < 1.0e-12 { 0.0 } else { v }
      let scaled = (clean * 10000.0).round() / 10000.0
      scaled.to_string()
    }
    Str(s) => s
  }
}

///|
/// ANSI SQL three-valued comparison: returns `None` when either operand is `Null`
/// or types are incompatible; otherwise returns `-1`, `0`, or `1`.
pub fn sql_compare(a : Value, b : Value) -> Int32? {
  match (a, b) {
    (Null, _) | (_, Null) => None
    (Bool(x), Bool(y)) =>
      Some(if x == y { 0 } else if !x && y { -1 } else { 1 })
    (Int(x), Int(y)) => Some(if x < y { -1 } else if x > y { 1 } else { 0 })
    (Float(x), Float(y)) =>
      if x.is_nan() || y.is_nan() {
        None
      } else {
        Some(if x < y { -1 } else if x > y { 1 } else { 0 })
      }
    (Int(x), Float(y)) =>
      if y.is_nan() {
        None
      } else {
        let xf = x.to_double()
        Some(if xf < y { -1 } else if xf > y { 1 } else { 0 })
      }
    (Float(x), Int(y)) =>
      if x.is_nan() {
        None
      } else {
        let yf = y.to_double()
        Some(if x < yf { -1 } else if x > yf { 1 } else { 0 })
      }
    (Str(x), Str(y)) => Some(x.lexical_compare(y))
    _ => None
  }
}

///|
/// ANSI SQL three-valued equality (`NULL = NULL` -> `Unknown`).
pub fn sql_eq(a : Value, b : Value) -> TriBool {
  match sql_compare(a, b) {
    Some(0) => True
    Some(_) => False
    None => Unknown
  }
}

///|
/// Group-by / Distinct / Result-equivalence equality where `NULL` equals `NULL`
/// and floats are compared with tiny tolerance (`1e-9`) for associative stability.
pub fn value_equiv(a : Value, b : Value) -> Bool {
  match (a, b) {
    (Null, Null) => true
    (Bool(x), Bool(y)) => x == y
    (Int(x), Int(y)) => x == y
    (Float(x), Float(y)) =>
      if x.is_nan() && y.is_nan() {
        true
      } else if x.is_nan() || y.is_nan() {
        false
      } else {
        (x - y).abs() <= 1.0e-9
      }
    (Int(x), Float(y)) =>
      if y.is_nan() {
        false
      } else {
        (x.to_double() - y).abs() <= 1.0e-9
      }
    (Float(x), Int(y)) =>
      if x.is_nan() {
        false
      } else {
        (x - y.to_double()).abs() <= 1.0e-9
      }
    (Str(x), Str(y)) => x == y
    _ => false
  }
}

///|
/// Total deterministic ordering over `Value` (`NULLS LAST` when `asc == true`,
/// `NULLS FIRST` when `asc == false`, matching PostgreSQL default `ORDER BY`).
pub fn value_order_cmp(a : Value, b : Value, asc : Bool) -> Int32 {
  match (a, b) {
    (Null, Null) => 0
    (Null, _) => if asc { 1 } else { -1 }
    (_, Null) => if asc { -1 } else { 1 }
    (Float(x), Float(y)) if x.is_nan() || y.is_nan() =>
      if x.is_nan() && y.is_nan() {
        0
      } else if x.is_nan() {
        if asc {
          1
        } else {
          -1
        }
      } else if asc {
        -1
      } else {
        1
      }
    (Float(x), Int(_)) if x.is_nan() => if asc { 1 } else { -1 }
    (Int(_), Float(y)) if y.is_nan() => if asc { -1 } else { 1 }
    _ =>
      match sql_compare(a, b) {
        Some(0) => 0
        Some(c) => if asc { c } else { -c }
        None => {
          let ta = a.data_type()
          let tb = b.data_type()
          let tc = Compare::compare(ta, tb)
          if asc {
            tc
          } else {
            -tc
          }
        }
      }
  }
}

///|
/// Exact SQL key equivalence (`NULL` equals `NULL`, `Int(x)` equals `Float(x.to_double())`,
/// `-0.0` equals `+0.0`), paired 1-to-1 with `value_hash` so `exact_key_equiv(a, b) => value_hash(a) == value_hash(b)`.
pub fn exact_key_equiv(a : Value, b : Value) -> Bool {
  match (a, b) {
    (Null, Null) => true
    (Null, _) | (_, Null) => false
    _ => sql_eq(a, b) == True
  }
}

///|
fn hash_canonical_double(x : Double) -> UInt32 {
  let clean = if x == 0.0 { 0.0 } else { x }
  let bits = clean.reinterpret_as_uint64()
  let lo = bits.to_uint()
  let hi = (bits >> 32).to_uint()
  (lo ^ hi) * 0xc2b2ae35U
}

///|
/// Stable hash for hash-join and hash-aggregation keys.
/// Preserves cross-type numeric hash consistency (`value_hash(Int(5)) == value_hash(Float(5.0))`).
pub fn value_hash(v : Value) -> UInt32 {
  match v {
    Null => 0x9e3779b9U
    Bool(true) => 0x517cc1b7U
    Bool(false) => 0x27220a95U
    Int(x) => hash_canonical_double(x.to_double())
    Float(x) => hash_canonical_double(x)
    Str(s) => s.hash().reinterpret_as_uint()
  }
}

///|
pub fn hash_combine_u32(acc : UInt32, h : UInt32) -> UInt32 {
  let mixed = acc ^ (h + 0x9e3779b9U + (acc << 6) + (acc >> 2))
  mixed
}

///|
/// Schema column descriptor.
#derive(@debug.Debug, Eq)
pub(all) struct ColumnDef {
  name : String
  col_type : DataType
  nullable : Bool
}

///|
priv struct StorageEpochGen {
  mut next_catalog_id : UInt64
  mut next_col_epoch : UInt64
}

///|
let storage_epoch_gen : StorageEpochGen = {
  next_catalog_id: 1UL,
  next_col_epoch: 1UL,
}

///|
fn alloc_catalog_id() -> UInt64 {
  let id = storage_epoch_gen.next_catalog_id
  storage_epoch_gen.next_catalog_id = id + 1UL
  id
}

///|
fn alloc_col_store_epoch() -> UInt64 {
  let ep = storage_epoch_gen.next_col_epoch
  storage_epoch_gen.next_col_epoch = ep + 1UL
  ep
}

///|
/// In-memory relational table with row storage and materialized typed columns.
#derive(@debug.Debug)
pub(all) struct Table {
  name : String
  columns : Array[ColumnDef]
  rows : Array[Array[Value]]
  mut col_store : ColTable?
  mut col_epoch : UInt64
}

///|
pub fn Table::new(name : String, columns : Array[ColumnDef]) -> Table {
  { name: name.to_lower(), columns, rows: [], col_store: None, col_epoch: 0UL, }
}

///|
pub fn Table::row_count(self : Table) -> Int32 {
  self.rows.length()
}

///|
pub fn Table::col_count(self : Table) -> Int32 {
  self.columns.length()
}

///|
pub fn Table::find_column(self : Table, col_name : String) -> Int32? {
  let target = col_name.to_lower()
  for i in 0..<self.columns.length() {
    if self.columns[i].name.to_lower() == target {
      return Some(i)
    }
  }
  None
}

///|
pub fn Table::normalize_row(
  self : Table,
  row : Array[Value],
) -> Array[Value] raise SqlOptError {
  if row.length() != self.columns.length() {
    raise ExecError(
      "Row arity mismatch on table '" +
      self.name +
      "': expected " +
      self.columns.length().to_string() +
      ", got " +
      row.length().to_string(),
    )
  }
  let normalized : Array[Value] = Array::make(row.length(), Null)
  for i in 0..<row.length() {
    let col = self.columns[i]
    let v = row[i]
    if v is Null {
      if !col.nullable {
        raise ExecError(
          "NULL value violates NOT NULL on column '" +
          self.name +
          "." +
          col.name +
          "'",
        )
      }
      normalized[i] = Null
    } else {
      match (col.col_type, v) {
        (TInt, Int(_))
        | (TFloat, Float(_))
        | (TBool, Bool(_))
        | (TStr, Str(_)) => normalized[i] = v
        (TFloat, Int(x)) => normalized[i] = Float(x.to_double())
        (TNull, _) => normalized[i] = v
        _ =>
          raise ExecError(
            "Type mismatch on column '" + self.name + "." + col.name + "'",
          )
      }
    }
  }
  normalized
}

///|
pub fn Table::insert_row(
  self : Table,
  row : Array[Value],
) -> Unit raise SqlOptError {
  let normalized = self.normalize_row(row)
  self.col_store = None
  self.col_epoch = 0UL
  self.rows.push(normalized)
}

///|
pub fn Table::insert_normalized_rows(
  self : Table,
  rows : Array[Array[Value]],
) -> Unit {
  if rows.length() > 0 {
    self.col_store = None
    self.col_epoch = 0UL
    for row in rows {
      self.rows.push(row)
    }
  }
}

///|
/// Stored view definition (lazily bound at query time).
#derive(@debug.Debug, Eq)
pub(all) struct ViewDef {
  name : String
  columns : Array[String]
  query_sql : String
}

///|
/// Relational catalog storing tables and views by case-insensitive name.
#derive(@debug.Debug)
pub(all) struct Catalog {
  catalog_id : UInt64
  mut schema_epoch : UInt64
  tables : Map[String, Table]
  views : Map[String, ViewDef]
}

///|
pub fn Catalog::new() -> Catalog {
  { catalog_id: alloc_catalog_id(), schema_epoch: 1UL, tables: {}, views: {}, }
}

///|
pub fn Catalog::register_table(self : Catalog, table : Table) -> Unit {
  self.tables[table.name.to_lower()] = table
  self.schema_epoch += 1UL
}

///|
pub fn Catalog::create_table(
  self : Catalog,
  name : String,
  columns : Array[ColumnDef],
) -> Table raise SqlOptError {
  let key = name.to_lower()
  if self.tables.contains(key) {
    raise BindError("Table already exists: " + key)
  }
  if self.views.contains(key) {
    raise BindError("View already exists: " + key)
  }
  let seen : Map[String, Bool] = Map([])
  for col in columns {
    let cname = col.name.to_lower()
    if seen.contains(cname) {
      raise BindError("duplicate column name: " + col.name)
    }
    seen[cname] = true
  }
  let tbl = Table::new(key, columns)
  self.tables[key] = tbl
  self.schema_epoch += 1UL
  tbl
}

///|
pub fn Catalog::create_view(
  self : Catalog,
  name : String,
  columns : Array[String],
  query_sql : String,
) -> ViewDef raise SqlOptError {
  let key = name.to_lower()
  if self.tables.contains(key) {
    raise BindError("Table already exists: " + key)
  }
  if self.views.contains(key) {
    raise BindError("View already exists: " + key)
  }
  let lower_cols : Array[String] = Array(capacity=columns.length())
  for c in columns {
    lower_cols.push(c.to_lower())
  }
  let def : ViewDef = { name: key, columns: lower_cols, query_sql, }
  self.views[key] = def
  self.schema_epoch += 1UL
  def
}

///|
pub fn Catalog::get_view(self : Catalog, name : String) -> ViewDef? {
  self.views.get(name.to_lower())
}

///|
pub fn Catalog::view_names(self : Catalog) -> Array[String] {
  let names : Array[String] = []
  for k, _ in self.views {
    names.push(k)
  }
  names.sort()
  names
}

///|
pub fn Catalog::get_table(self : Catalog, name : String) -> Table? {
  self.tables.get(name.to_lower())
}

///|
pub fn Catalog::table_names(self : Catalog) -> Array[String] {
  let names : Array[String] = []
  for k, _ in self.tables {
    names.push(k)
  }
  names.sort()
  names
}

///|
/// Deterministic hardware-independent operator work counters.
#derive(@debug.Debug, Eq)
pub(all) struct ExecStats {
  mut rows_scanned : Int32
  mut tuples_evaluated : Int32
  mut predicate_evals : Int32
  mut join_comparisons : Int32
  mut hash_builds : Int32
  mut hash_probes : Int32
  mut sort_comparisons : Int32
  mut subquery_evals : Int32
  mut output_rows : Int32
  mut logical_rows_scanned : Int32
  mut logical_join_cmps : Int32
  mut logical_hash_builds : Int32
  mut logical_hash_probes : Int32
  mut logical_sort_cmps : Int32
}

///|
pub fn ExecStats::new() -> ExecStats {
  {
    rows_scanned: 0,
    tuples_evaluated: 0,
    predicate_evals: 0,
    join_comparisons: 0,
    hash_builds: 0,
    hash_probes: 0,
    sort_comparisons: 0,
    subquery_evals: 0,
    output_rows: 0,
    logical_rows_scanned: 0,
    logical_join_cmps: 0,
    logical_hash_builds: 0,
    logical_hash_probes: 0,
    logical_sort_cmps: 0,
  }
}

///|
/// Total logical tuple-level / vectorized-block work counter used across rounds.
pub fn ExecStats::total_work(self : ExecStats) -> Int32 {
  self.rows_scanned +
  self.tuples_evaluated +
  self.predicate_evals +
  self.join_comparisons +
  self.hash_builds +
  self.hash_probes +
  self.sort_comparisons
}

///|
/// Uniform tuple-level logical operations executed regardless of batch/word encoding
/// (`O0..O7` apples-to-apples metric).
pub fn ExecStats::logical_work(self : ExecStats) -> Int32 {
  self.logical_rows_scanned +
  self.logical_join_cmps +
  self.logical_hash_builds +
  self.logical_hash_probes +
  self.logical_sort_cmps
}

///|
/// Materialized query result with column headers, rows, and operator counters.
#derive(@debug.Debug)
pub(all) struct QueryResult {
  columns : Array[String]
  rows : Array[Array[Value]]
  stats : ExecStats
}

///|
pub fn row_equiv(a : Array[Value], b : Array[Value]) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i in 0..<a.length() {
    if !value_equiv(a[i], b[i]) {
      return false
    }
  }
  true
}

///|
pub fn canonical_row_cmp(a : Array[Value], b : Array[Value]) -> Int32 {
  let n = if a.length() < b.length() { a.length() } else { b.length() }
  for i in 0..<n {
    if !value_equiv(a[i], b[i]) {
      let c = value_order_cmp(a[i], b[i], true)
      if c != 0 {
        return c
      }
    }
  }
  a.length().compare(b.length())
}

///|
/// Verify semantic equivalence between two `QueryResult`s (`ordered = true`
/// when top-level `ORDER BY` is present; multiset equality when `ordered = false`).
pub fn results_equiv(a : QueryResult, b : QueryResult, ordered~ : Bool) -> Bool {
  if a.rows.length() != b.rows.length() {
    return false
  }
  if a.rows.length() == 0 {
    return a.columns.length() == b.columns.length()
  }
  if ordered {
    for i in 0..<a.rows.length() {
      if !row_equiv(a.rows[i], b.rows[i]) {
        return false
      }
    }
    true
  } else {
    let ra = a.rows.copy()
    let rb = b.rows.copy()
    ra.sort_by(canonical_row_cmp)
    rb.sort_by(canonical_row_cmp)
    for i in 0..<ra.length() {
      if !row_equiv(ra[i], rb[i]) {
        return false
      }
    }
    true
  }
}

///|
/// Render a `QueryResult` as an aligned ASCII/Markdown table.
pub fn QueryResult::format_table(self : QueryResult) -> String {
  let buf = StringBuilder()
  for i in 0..<self.columns.length() {
    if i > 0 {
      buf.write_string(" | ")
    }
    buf.write_string(self.columns[i])
  }
  buf.write_string("\n")
  for i in 0..<self.columns.length() {
    if i > 0 {
      buf.write_string("-+-")
    }
    buf.write_string("---")
  }
  buf.write_string("\n")
  for row in self.rows {
    for i in 0..<row.length() {
      if i > 0 {
        buf.write_string(" | ")
      }
      buf.write_string(row[i].format())
    }
    buf.write_string("\n")
  }
  buf.to_string()
}
