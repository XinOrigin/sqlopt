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

description = "Pure-MoonBit cost-based SQL query optimizer (O0..O8: 6-state NullAbs, Cascades Memo, DPhyp hypergraph bushy joins, ColIndex PK/UnclusteredCSR, sorted StrCol dictionaries, 64-row ZoneMaps, Whole-Stage Push Fusion, O8 flat compiled pipeline; Round 10 adds RIGHT/FULL/NATURAL JOIN, CREATE VIEW, INSERT ... SELECT, window functions, IN-list hash set, LIKE prefix, IS NULL probe, Top-K heap, WITH column aliases, UNION DISTINCT, WITH RECURSIVE; 92/92 moon prove Z3 goals across 44 theorems, SQLite 3.45.1 180/180 differential conformance, G01-G30 anti-overfit genbench, 248/248 tests x 4 backends)."
