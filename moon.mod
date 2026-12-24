name = "XinOrigin/sqlopt"

version = "0.15.0"

readme = "README.mbt.md"

repository = "https://github.com/XinOrigin/sqlopt"

license = "Apache-2.0"

keywords = [
  "sql",
  "query-optimizer",
  "cbo",
  "cascades",
  "dphyp",
  "columnar",
  "formal-verification",
  "database",
  "olap",
]

preferred_target = "wasm-gc"

description = "Pure-MoonBit cost-based SQL query optimizer (O0..O8: 6-state NullAbs, Cascades Memo, DPhyp hypergraph bushy joins, ColIndex PK/UnclusteredCSR, sorted StrCol dictionaries, 64-row ZoneMaps, Whole-Stage Push Fusion, O8 flat compiled pipeline, RIGHT/FULL/NATURAL JOIN, CREATE VIEW, INSERT ... SELECT, window functions, WITH RECURSIVE, UNION DISTINCT, IN-list hash set, LIKE prefix range, IS NULL probe, Top-K heap, 92/92 moon prove Z3 goals across 44 theorems, 180/180 SQLite 3.45.1 differential conformance, and G01–G30 genbench)."
