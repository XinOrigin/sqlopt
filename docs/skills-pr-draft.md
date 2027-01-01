# `moonbitlang/skills` 上游 PR 草稿：`sqlopt` Agent Skill

> 状态：**草稿（未向上游开 PR）**
>
> 对应任务：Round 10 W4-04（`R10-W4-04`），跟踪 Issue：[XinOrigin/sqlopt#8](https://github.com/XinOrigin/sqlopt/issues/8)
>
> 说明：当前账号对 `moonbitlang/skills` 只有只读权限（`permissions.push = false`），因此不能直接推送分支或开 PR。审阅通过后，请 fork 仓库、添加 `skills/sqlopt/SKILL.md` 并提交 PR；或由有权限的维护者协助提交。**本文件不修改项目根目录的 `SKILL.md`**（由 W4-03 文档任务维护），只作为上游 skill 的独立草稿。

---

## 源码与注册表的版本边界

此草稿面向已发布的 `0.15.0`。本地开发源码的 `DENSE_RANK` 和显式 `ROWS`、`RANGE` 用例可通过 `moon test README.mbt.md --deny-warn --target all` 复核。待新版本实际发布并在独立项目验证后，再更新下方安装示例、窗口限制和验证计数。

## 1. 上游仓库约定（已核对）

`moonbitlang/skills` 的结构与约定（2026-12-24 查看 `master`）：

- 每个 skill 是 `skills/<name>/SKILL.md` 的独立目录，可带 `references/` 等辅助文件；
- `SKILL.md` 使用 YAML frontmatter：`name` 与 `description`（`description` 说明何时触发）；
- 安装方式：`npx skills@latest add moonbitlang/skills --skill sqlopt`；
- 仓库 README 明确：installable skills 以普通目录提交，不要用 submodule 或 symlink；
- `skills.sources.json` 只用于从上游仓库同步的 vendored skills；`sqlopt` 是原生新 skill，**不需要**加入 `skills.sources.json`；
- `.claude-plugin/marketplace.json` 的 plugin `source` 为 `./`，新增 `skills/sqlopt/` 后会被自动发现，**不需要**改 marketplace/plugin 清单；
- 仓库 CI/维护脚本的校验包括：`npx skills@latest add . --list`、`git diff --check -- . ':(exclude)skills/**'`。

---

## 2. 拟提交文件：`skills/sqlopt/SKILL.md`

将下面的内容保存为 `skills/sqlopt/SKILL.md`（约 170 行，基于项目 `SKILL.md` 精简并适配上游格式；版本号与计数以 `v1.5.0` / `0.15.0` 为准，后续发布时同步更新）：

~~~~markdown
---
name: sqlopt
description: Use the pure-MoonBit XinOrigin/sqlopt cost-based SQL query optimizer and columnar execution engine (O0_Baseline through O8_CompiledPipeline, Cascades Memo, DPhyp hypergraph joins, 6-state NullAbs, window functions, moon prove formal invariants, SQLite differential conformance) when embedding analytical SQL in MoonBit, inspecting multi-level query plans, running differential SQL tests, or extending optimizer rules.
---

# sqlopt — Pure-MoonBit SQL Optimizer & Analytical Engine

Use this skill when a MoonBit project needs an embedded analytical SQL engine, a cost-based optimizer reference, or a differential-testing oracle for SQL semantics.

`XinOrigin/sqlopt` is a zero-dependency, pure-MoonBit analytical SQL query optimizer and vectorized execution engine supporting all four MoonBit backends (`wasm-gc`, `wasm`, `js`, `native`). It implements nine progressive optimization tiers (`O0_Baseline` through `O8_CompiledPipeline`), `moon prove` (Why3 + Z3) formal invariants, and independent SQLite 3.45.1 differential conformance.

## Install

```bash
moon add XinOrigin/sqlopt
```

Import `"XinOrigin/sqlopt"` (and optionally `"XinOrigin/sqlopt/plan"` or `"XinOrigin/sqlopt/types"`) in `moon.pkg`:

```moonbit
import {
  "XinOrigin/sqlopt",
  "XinOrigin/sqlopt/types",
}
```

## Core usage

### 1. Create tables, insert data, `ANALYZE`, and query

Always run `ANALYZE;` (or `db.analyze_all()`) after bulk inserts so the cost-based optimizer can use exact NDV, Top-K MCV, 16-bucket equi-depth histograms, clustered sort flags, 64-row ZoneMaps/Bloom synopses, per-column `ColIndex` (`DenseIdentityPK` / `UniqueDirect` / `MultiCSR`), sorted `StrCol` dictionaries, and `ClusteredCSR` directories:

```moonbit
let db = @sqlopt.Database::new(level=O7_HolisticFusion)
let _ = db.exec_script(
  "CREATE TABLE depts (id INT NOT NULL, name TEXT NOT NULL);" +
  "CREATE TABLE users (id INT NOT NULL, dept_id INT, salary FLOAT);" +
  "INSERT INTO depts VALUES (1, 'Compiler'), (2, 'Storage');" +
  "INSERT INTO users VALUES (10, 1, 180.0), (11, 1, 220.0), (12, 2, 195.0);" +
  "ANALYZE;",
)
let res = db.query(
  "SELECT d.name, COUNT(*) AS cnt, SUM(u.salary) AS payroll " +
  "FROM depts d JOIN users u ON d.id = u.dept_id " +
  "GROUP BY d.name ORDER BY payroll DESC",
)
```

### 2. Compare optimization levels and inspect plans

`query_with_level(sql, level)` runs the same query at any tier. `@types.results_equiv(a, b, ordered=true)` checks bit-exact result equivalence:

```moonbit
let sql =
  #|SELECT d.name, COUNT(*) AS staff
  #|FROM depts d LEFT JOIN users u ON d.id = u.dept_id
  #|WHERE u.salary > 100.0
  #|GROUP BY d.name
let r0 = db.query_with_level(sql, O0_Baseline)
let r7 = db.query_with_level(sql, O7_HolisticFusion)
assert_true(@types.results_equiv(r0, r7, ordered=true))

let report = db.explain(sql, level=O7_HolisticFusion, analyze=true)
println(report)
```

`O7` promotes the `LEFT JOIN` to `INNER JOIN` via 6-state `NullAbs` because `WHERE u.salary > 100.0` rejects `NULL`s. `explain` prints logical plan, physical plan, and execution stats (`output_rows`, `rows_scanned`, `join_cmps`, `hash_probes`, `subq_evals`, `total_work`, `logical_work`).

### 3. Window functions

Supported: `ROW_NUMBER()`, `RANK()`, and `SUM` / `AVG` / `COUNT` / `COUNT(*)` `OVER ([PARTITION BY ...] [ORDER BY ...])`.

```sql
SELECT
  id,
  ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC) AS rn,
  RANK()       OVER (PARTITION BY grp ORDER BY k ASC) AS rk,
  SUM(v)       OVER (PARTITION BY grp ORDER BY k ASC) AS running_sum
FROM t
ORDER BY id;
```

Semantics: `ASC NULLS LAST` / `DESC NULLS FIRST`; stable input-index tie-break; window aggregates use the SQL default frame (whole partition without `ORDER BY`, `RANGE UNBOUNDED PRECEDING AND CURRENT ROW` peer groups with `ORDER BY`). Window functions are allowed only in `SELECT` / `ORDER BY` (and derived-table/CTE `SELECT`), not in `WHERE` / `JOIN ON` / `GROUP BY` / `HAVING`.

### 4. SQL surface

- DDL/DML: `CREATE TABLE`, `INSERT INTO ... VALUES`, `INSERT INTO ... SELECT`, `CREATE VIEW` (with optional column list), `ANALYZE`, `EXPLAIN [ANALYZE]`.
- Queries: `SELECT`, `DISTINCT`, `WHERE`, `GROUP BY`, `HAVING`, `ORDER BY` (multi-key, `ASC`/`DESC`, expressions, aliases, ordinals), `LIMIT`/`OFFSET` (including negative `OFFSET` clamping), `JOIN` (`INNER`, `LEFT`, `RIGHT`, `FULL OUTER`, `CROSS`, `NATURAL`, `USING`), `WITH` CTEs (non-recursive and linear recursive, column aliases), `UNION [ALL]` / `INTERSECT` / `EXCEPT`, derived tables, correlated `EXISTS` / `NOT EXISTS` / `IN` / `NOT IN` subqueries, `CASE WHEN`, `COALESCE`, `BETWEEN`, `LIKE` (case-sensitive, no `ESCAPE`).
- Supported: `WITH RECURSIVE` linear `UNION` / `UNION ALL` with multi-column state, deduplication, and iteration/row limits.
- The repository adds `DENSE_RANK()` after 0.15.0. Check the installed version before using it.
- Not supported: explicit window frames, `LAG`/`LEAD`/`NTILE`, window functions mixed with `GROUP BY`/aggregates in the same `SELECT` (use a CTE/derived table), `DISTINCT` inside window aggregates.

## Optimization levels

| Level | Key idea |
| :--- | :--- |
| `O0_Baseline` | Lexical-order `NestedLoopJoin` reference oracle |
| `O1_Rewrite` | 6-state `NullAbs` outer-to-inner promotion, subquery unnesting, constant folding, pushdown, column pruning |
| `O2_Physical` | Canonical `Int`/`Float` key hashing, smaller-build `PHashJoin`, streaming `Semi`/`Anti` |
| `O3_DPhypCBO` | MCV + 16-bucket histograms, `DPhyp` hypergraph bushy joins, Bloom64 runtime filters |
| `O4_Cascades` | Top-down `Memo`, `OrderSpec` propagation (`RangeScan` -> `PMergeJoin` -> `PStreamAggregate` -> sort elision), branch-and-bound pruning |
| `O5_Vectorized` | `#valtype` flat-array Memo arena, carry-rippling `DPhyp`, 64-bit SWAR columnar execution |
| `O6_LateMat` | `SelBatch` late materialization, 64-row ZoneMaps, `ClusteredCSR`, `FAffineMul`, dead-slot pruning |
| `O7_HolisticFusion` | Data-free `HolisticProgram` IR, `LProbePK`, adaptive `UnclusteredCSR`, sorted `StrCol` dictionary comparisons |
| `O8_CompiledPipeline` | Flat `#valtype` `CStep`/`CPred` compiled pipeline with `O7` fallback |

## Package architecture

- `XinOrigin/sqlopt/types`: ANSI 3VL `Value`, `Catalog`, `ColTable`/`ColVec`, 64-bit SWAR bitmaps, sorted `StrCol`, 64-row ZoneMaps/Bloom synopses, `ColIndex`, `ClusteredCSR`, `UnclusteredCSR`, dual `ExecStats` (`total_work()` and `logical_work()`).
- `XinOrigin/sqlopt/sql`: streaming LL(1) lexer, Pratt expression parser, DDL/DML/`SELECT` parser.
- `XinOrigin/sqlopt/plan`: `#valtype` `ColId`/`RelSet`, binder, `LogicalPlan`, `PhysicalPlan`, `HolisticProgram` IR, `EXPLAIN` formatters.
- `XinOrigin/sqlopt/stats`: zero-sorting columnar `ANALYZE`, MCV/histogram selectivity, Z3-bounded join cardinality.
- `XinOrigin/sqlopt/optimizer`: `O0`–`O7` tiers (`baseline.mbt`, `rewrite.mbt`, `physical.mbt`, `dphyp.mbt`, `cascades.mbt`, `vectorized.mbt`).
- `XinOrigin/sqlopt/exec`: row reference executor, 64-bit SWAR columnar engine, late-materialization engine, fused push pipeline, `O8` compiled pipeline.
- `XinOrigin/sqlopt/verified`: `moon prove` (Why3 + Z3) invariants across `invariants.mbt` + `specs.mbtp`.

## Verification commands

```bash
moon fmt --check
moon check --deny-warn --target all
moon test --deny-warn --target all
moon prove --deny-warn verified
moon build cmd/main --target native --release
python3 scripts/sqlite_conformance.py --levels O0,O7,O8 --markdown-report CONFORMANCE.md
python3 scripts/genbench_gate.py
```

- `moon prove` requires Why3 and Z3 on `PATH`.
- `sqlite_conformance.py` requires the native CLI binary built above and Python 3 with stdlib `sqlite3` (SQLite 3.45.1).
- `genbench_gate.py` enforces `O7 === O0` bit-exact equivalence and `O8`/`O7` deterministic work parity on `G01`–`G30`.

## Common pitfalls

- **Run `ANALYZE` after bulk inserts.** Without stats, `O3+` falls back to default selectivity; stale stats automatically disable clustered range assumptions.
- **NULL ordering.** `sqlopt` uses `ASC NULLS LAST` / `DESC NULLS FIRST`; align SQLite comparisons with `NULLS LAST` / `NULLS FIRST` when writing differential tests.
- **`LIKE` is case-sensitive and has no `ESCAPE`.** `LIKE 'prefix%'` is rewritten to a range only in boolean predicate positions, never under `NOT`.
- **`O8` falls back to `O7`** for unsupported shapes (e.g. small driving scans, left joins, semi/anti steps); `O8` work parity with `O7` is intentional.
- **JS CLI argv.** `cmd/main` now normalizes Node `process.argv` under `#cfg(target="js")`, preserving the existing `[program, command, ...args]` contract. `moon run cmd/main --target js -- --dump-tpch 1` and `--conformance 1 O7 "SELECT 1"` are covered by smoke checks.

## References

- Repository: <https://github.com/XinOrigin/sqlopt>
- Quickstart: <https://github.com/XinOrigin/sqlopt/blob/main/docs/quickstart-zh.md>
- Technical walkthrough: <https://github.com/XinOrigin/sqlopt/blob/main/docs/walkthrough.md>
- Design notes: <https://github.com/XinOrigin/sqlopt/blob/main/DESIGN.md>
- Conformance report: <https://github.com/XinOrigin/sqlopt/blob/main/CONFORMANCE.md>
- Good first issues: <https://github.com/XinOrigin/sqlopt/blob/main/docs/good-first-issues.md>
~~~~

---

## 3. 上游 PR 标题与正文

**Title**：`Add sqlopt skill`

**Body**：

```markdown
## Summary
- Add a native `sqlopt` skill under `skills/sqlopt/SKILL.md`.
- Covers installation, core `Database` usage (`exec_script`, `ANALYZE`, `query`, `query_with_level`, `explain`), supported SQL surface, `O0`–`O8` optimization tiers, package architecture, verification commands, and common pitfalls.
- Based on the project's `SKILL.md` and `docs/walkthrough.md`, condensed and adapted to the `moonbitlang/skills` frontmatter/directory format.

## Why
`XinOrigin/sqlopt` is a pure-MoonBit cost-based SQL optimizer and analytical engine with formal verification and SQLite differential conformance. A skill helps MoonBit agents discover the package, use the right APIs, and run the project's verification commands without guessing.

## Validation
- `npx skills@latest add . --list` lists `sqlopt`.
- `git diff --check -- . ':(exclude)skills/**'` passes.
- Project-side commands referenced by the skill:
  - `moon check --deny-warn --target all`
  - `moon test --deny-warn --target all`
  - `moon prove --deny-warn verified`
  - `python3 scripts/sqlite_conformance.py --levels O0,O7,O8`
  - `python3 scripts/genbench_gate.py`

## Notes
- Native skill (not vendored), so no `skills.sources.json` entry is needed.
- No changes to `.claude-plugin/marketplace.json` or `plugin.json`; the plugin source is `./`.
```

---

## 4. 提交步骤（审阅通过后）

```bash
# 1. Fork moonbitlang/skills（当前账号无 push 权限）
gh repo fork moonbitlang/skills --clone
cd skills

# 2. 创建分支并添加上面的 SKILL.md
git switch -c add-sqlopt-skill
mkdir -p skills/sqlopt
# 将 §2 的内容保存为 skills/sqlopt/SKILL.md

# 3. 本地校验
npx skills@latest add . --list
git diff --check -- . ':(exclude)skills/**'
git status --short

# 4. 提交并推送 fork，然后开 PR
git add skills/sqlopt/SKILL.md
git commit -m "Add sqlopt skill"
git push -u origin add-sqlopt-skill
gh pr create --repo moonbitlang/skills \
  --title "Add sqlopt skill" \
  --body-file ../pr-body.md
```

> 注意：在确认上游维护者接受该 skill 之前，不要直接向 `moonbitlang/skills` 主分支推送；PR 合并后，在 [XinOrigin/sqlopt#8](https://github.com/XinOrigin/sqlopt/issues/8) 记录 PR 链接，并验证 `npx skills@latest add moonbitlang/skills --skill sqlopt` 可安装。

---

## 5. 与项目 `SKILL.md` 的差异

| 项目 | 项目根 `SKILL.md`（W4-03 维护） | 上游 `skills/sqlopt/SKILL.md`（本草案） |
| :--- | :--- | :--- |
| 用途 | 仓库内 AI agent 集成指南 | 上游可安装 skill，供任意 MoonBit 项目发现 |
| 长度 | 较详细（包架构、全部级别） | 精简（约 170 行），保留核心用法、SQL 表面、级别表、验证命令、常见坑 |
| 版本/计数 | 随发布更新 | 以 `v1.5.0` / `0.15.0` 为基线，避免写死易过期数字；指向仓库文档获取最新值 |
| 路径引用 | 仓库相对路径 | GitHub 绝对链接，便于安装后阅读 |
| 维护 | W4-03 / 发布任务 | 上游 PR 合并后由 `sqlopt` 维护者与上游同步 |

---

## 6. 验证记录（本地）

- 已核对 `moonbitlang/skills` 的 `README.md`、`skills/` 目录、`.claude-plugin/marketplace.json`、`skills.sources.json` 与 `.github/workflows/sync-upstream-skills.yml`。
- 已确认当前 GitHub 账号对 `moonbitlang/skills` 的权限为只读（`admin=false, maintain=false, push=false`），因此未创建 fork、未推送、未开 PR。
- 发布基线 `v1.5.0` 的项目计数为 `248×4`、`92` prove goals、`180/180` SQLite conformance、`G01–G30`。开发分支新增 #41、#37 和 #40 测试。MoonBit `0.1.20261218` 已通过四后端测试，旧版 native 链接问题见[工具链审计](audits/moonbit-native-ice.md)。最新差分结果见[报告](../CONFORMANCE.md)。
