# Round 10 交叉审查 A（SQL 表面，`R10-W4-01`，v1.5.0 / 0.15.0）

> 审查分支：`round10/review-a`（基于 `round10/integration` @ `8d937f8`）
> 审查日期：2026-12-24
> 结论：**PASS（修复 4 个 blocker 后）** — SQL 表面语义与 SQLite 3.45.1 差分一致，`O0..O8` 等价；已修复 `WITH RECURSIVE` 多分支/复合 base/错误路径 catalog 泄漏、递归 `UNION` 数值去重死循环、`exec_script("EXPLAIN WITH RECURSIVE ...")` 绑定失败、`view` 隐式别名回归；`moon fmt --check`、`moon check --deny-warn`、`moon test --deny-warn` 全绿，conformance 180/180。

## 1. 审查范围与方法

- **契约**：`03-verification-contract.md` §R10-W4-01、§1.4 A97–A168；`01-sql-contract.md`（以 W3-03 实际实现为准：`WITH RECURSIVE`、`UNION/INTERSECT/EXCEPT DISTINCT` 已支持）。
- **代码审查**：`sql/parser.mbt`、`sqlopt.mbt`、`plan/`、`exec/`、`optimizer/` 中 Round 10 新增路径（RIGHT/FULL/NATURAL JOIN、视图、INSERT…SELECT、窗口函数、集合运算、WITH 别名/递归、Top-K、IN-list、LIKE 前缀、IS NULL 探针、负 LIMIT/OFFSET、重复列名、CLI JSON 转义）。
- **差分验证**：以 SQLite 3.45.1 为 oracle，对约 200 条探针查询逐条比较列名/行/错误（含 `O0`、`O7`、`O8` 三档与 `O0..O8` 全档等价性）；递归探针使用 SQLite progress handler 防止无限递归挂起。
- **测试审查**：核对既有 Round 10 测试断言未被弱化；新增 `sqlopt_round10_review_a_test.mbt`（4 个测试函数）覆盖本次修复。

## 2. 检查项与结论

| 检查项 | 结论 | 证据 |
| :--- | :---: | :--- |
| RIGHT / FULL OUTER JOIN 3VL 与 NULL 补行 | PASS | `sqlopt_round10_fulljoin_test.mbt` 全绿；差分探针（ON/WHERE、USING、多表链、NULL 键）与 SQLite 一致 |
| NATURAL JOIN 列合并与 USING 合并列 | PASS | `sqlopt_round10_natural_test.mbt`、`sqlopt_round10_joins_test.mbt` 全绿；差分一致（左侧重复列名歧义见 §4 非 blocker） |
| NOT IN / NOT LIKE 3VL | PASS | 差分探针（NULL 列表、空子查询、转义、大小写）与 SQLite 一致；`sqlopt_round10_like_test.mbt`、`sqlopt_round10_inlist_test.mbt` 全绿 |
| 窗口函数（ROW_NUMBER/RANK、聚合 OVER、NULL 排序、GROUP BY+窗口） | PASS | `sqlopt_round10_window_test.mbt`、`sqlopt_round10_window_agg_test.mbt` 全绿；差分一致（非 blocker 偏差见 §4） |
| 集合运算（UNION/UNION ALL/INTERSECT/EXCEPT、DISTINCT 别名、复合 ORDER BY/LIMIT/OFFSET） | PASS | `sqlopt_round10_setops_test.mbt` 全绿；差分一致 |
| CREATE VIEW / INSERT…SELECT / INSERT…VALUES | PASS | `sqlopt_round10_view_test.mbt`、`sqlopt_round10_insert_select_test.mbt` 全绿；差分一致 |
| WITH 列别名 / 链式 / 嵌套 / 集合运算 body | PASS | `sqlopt_round10_syntax_test.mbt` 全绿；差分一致 |
| WITH RECURSIVE（线性、多分支、复合 base、UNION 去重、LIMIT/OFFSET、错误路径） | PASS（修复后） | 见 §3 B1/B2；新增测试全绿；差分与 SQLite 一致 |
| 负 LIMIT / 负 OFFSET / INT32_MAX 边界 | PASS | `sqlopt_round10_audit_fixes_test.mbt` 全绿；差分探针（`LIMIT -1`、`OFFSET -1`、`LIMIT 2147483647 OFFSET 2147483647`）一致 |
| 重复列名（`SELECT *` JOIN、`CREATE TABLE` 重复列） | PASS | `sqlopt_round10_audit_fixes_test.mbt` 全绿；差分一致（不重命名见 §4） |
| Top-K / LIMIT / OFFSET 溢出与容量 | PASS | `sqlopt_round10_topk_test.mbt` 全绿；`off + lim` 以 `Int64` 计算，无 Int32 溢出 |
| 递归深度 / 迭代 / 行数上限 | PASS（修复后） | 迭代 1000 上限、行数 100000 上限保留；失败后 catalog 正确恢复（B1） |
| O8 回退与 O0..O8 等价性 | PASS | 新增测试与既有 Round 10 测试均对 `O0..O8` 逐档 `results_equiv`；conformance O0/O7/O8 180/180 |
| 错误信息（Parse/Bind/Exec） | PASS（修复后） | 递归错误文案与 SQLite 语义对齐（B1）；`EXPLAIN WITH RECURSIVE` 不再误报 Circular（B3） |
| EXPLAIN / EXPLAIN ANALYZE 标注 | PASS（修复后） | 递归 CTE、集合运算、视图、窗口的 EXPLAIN 输出含 Logical/Physical/Set Operation/Execution Stats；`exec_script` 路径修复（B3） |
| 关键字隐式别名兼容（`view`） | PASS（修复后） | 见 §3 B4；`SELECT 1 view`、`FROM (...) view`、`FROM t view` 与 SQLite 一致 |
| `.mbti` 刷新 | PASS | `moon info` 无 diff（本次未新增 `pub` 符号） |
| `moon fmt --check` | PASS | 退出 0 |
| 无未使用代码 / 调试输出 / 临时文件 | PASS | 审查后删除临时 scratch 测试；`git status` 仅含预期文件 |
| 既有测试未被弱化 | PASS | 未修改任何既有测试断言；新增测试独立文件 |

## 3. 发现并修复的 blocker

### B1. `WITH RECURSIVE` 多分支 / 复合 base / 错误路径 / catalog 泄漏

- **位置**：`sqlopt.mbt` `Database::materialize_recursive_ctes`（约 321–580 行）。
- **问题**：
  1. 旧实现把 `q.set_ops` 的全部后续分支都当作递归项，且要求每个分支都引用递归表；无法表达「多个 base 分支 + 递归后缀」或「多个递归项」（如 `SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT x+1 FROM c ...`、`... UNION ALL SELECT x+1 FROM c ... UNION ALL SELECT x+2 FROM c ...`），并把合法的多 base 分支误报为错误。
  2. 旧实现只允许 `UNION`/`UNION ALL` 作为所有 set-op，且把 `UNION` 与 `UNION ALL` 混用时的语义处理错误；`INTERSECT`/`EXCEPT` 作为 base 分支被拒绝。
  3. 非自引用 CTE 会先执行一次 base 再执行完整查询（重复执行/副作用）。
  4. 递归迭代超限或行数超限抛错时，没有恢复被覆盖的 catalog 表/视图/统计：原表被部分递归表覆盖、原视图被删除（后续查询读到脏数据）。
  5. CTE body 内的 `LIMIT`/`OFFSET` 被忽略，无法提前终止无限递归。
- **修复**：
  - 按 SQLite 规则定位第一个引用递归表的 set-op 分支为递归后缀起点 `rec_start`：其前为 base（允许 `UNION`/`UNION ALL`/`INTERSECT`/`EXCEPT` 复合），其后为递归后缀。
  - 递归后缀每个分支必须引用递归表，否则 `BindError: Recursive CTE term must reference the recursive table: <name>`；进入递归后缀的 op 必须为 `UNION`/`UNION ALL`，否则沿用 `BindError: Recursive CTE only supports UNION and UNION ALL: <name>`；递归后缀内部 op 必须为 `UNION ALL`，否则 `BindError: Recursive CTE only supports UNION ALL between recursive terms: <name>`；base 引用递归表报 `BindError: Circular CTE reference: <name>`。
  - 非自引用 CTE 直接执行完整查询一次。
  - 支持 CTE body 内 `LIMIT`/`OFFSET`（含负值语义、`LIMIT 0`、`OFFSET` 越界），并在达到 `offset + limit` 时提前终止递归（`LIMIT 3` 可终止无界递归）。
  - 在 `materialize_recursive_ctes` 入口注册 `errdefer self.restore_recursive_ctes(...)`，任何绑定/执行错误都会恢复原表、原视图与原统计。
- **测试**：`sqlopt_round10_review_a_test.mbt` 前 3 个测试函数（多分支/复合 base/数值去重、LIMIT/OFFSET 与提前终止、错误路径与 catalog 恢复）。

### B2. 递归 `UNION` 数值去重死循环（Int 1 vs Float 1.0）

- **位置**：`sqlopt.mbt` `rec_value_key`（约 195 行）。
- **问题**：`rec_value_key` 对 `Float` 使用 `"F" + f.to_string()`，而 `exact_key_equiv` 将整数值 Float 与 Int 视为相等；`WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT 1.0 FROM c WHERE x = 1)` 中 `1.0` 与 `1` 键不同，导致无限迭代直至超限。
- **修复**：整数值且处于 Int32 范围的 `Float` 规范化为 `"I" + f.to_int().to_string()`，与 `exact_key_equiv` 一致。
- **测试**：`sqlopt_round10_review_a_test.mbt` 中 `SELECT 1 UNION SELECT 1.0 FROM c WHERE x = 1` 与 `x < 2` 两条断言。

### B3. `exec_script("EXPLAIN WITH RECURSIVE ...")` 误报 `Circular CTE reference`

- **位置**：`sqlopt.mbt` `Database::exec_script` Explain 分支（约 1061 行）。
- **问题**：Explain 分支仅判断 `sel.set_ops.length() == 0`，递归 CTE 查询走普通绑定路径，未先物化递归 CTE，导致 `BindError: Circular CTE reference`。
- **修复**：条件改为 `sel.set_ops.length() == 0 && !has_recursive_cte(sel)`，递归 CTE 走 `explain_select_with_stats` 的物化路径。
- **测试**：`sqlopt_round10_review_a_test.mbt` 第 4 个测试函数（`EXPLAIN` 与 `EXPLAIN ANALYZE` 经 `exec_script`）。

### B4. `view` 关键字作为隐式别名回归

- **位置**：`sql/parser.mbt` `Parser::parse_opt_alias`（约 146 行）。
- **问题**：v1.4.0/SQLite 允许 `SELECT 1 view`、`FROM (SELECT ...) view`、`FROM t view`；Round 10 引入 `KwView` 后未加入隐式别名集合，导致解析失败。
- **修复**：`parse_opt_alias` 增加 `KwView => Some("view")` 分支。
- **测试**：`sqlopt_round10_review_a_test.mbt` 第 4 个测试函数（列别名、派生表别名、表别名、限定引用、`ORDER BY view`、`AS view`）。

## 4. 非 blocker 偏差记录（不修，供后续版本参考）

以下行为与 SQLite 3.45.1 存在差异，但不影响契约 A97–A168 与既有测试，记录为已知偏差：

1. `WITH RECURSIVE` 仅支持顶层查询；出现在子查询/派生表/CTE body/视图 body 时报 `Circular CTE reference`。
2. 外层 `LIMIT` 不能使无限递归提前终止（物化全量后截断）；CTE body 内 `LIMIT` 可提前终止。
3. 递归项含聚合时迭代超限报错，而非 SQLite 的 `recursive aggregate queries not supported`。
4. 递归项多次引用递归表时 sqlopt 正常计算，SQLite 报 multiple references 错误。
5. 递归 CTE 中 `ORDER BY` 被忽略；SQLite 对未别名列会校验列名并报错。
6. `WITH recursive(x) AS ...` 仍按旧契约报 `ParseError: Recursive CTEs are not supported`（既有测试断言）。
7. `LIMIT 2147483648` 超出 Int32 报 `ParseError`（SQLite 接受 64 位整数）。
8. 仅 `OFFSET` 无 `LIMIT` 时 sqlopt 接受，SQLite 语法错误。
9. `UNION ALL DISTINCT` 报 `Expected keyword SELECT after set operator`。
10. NATURAL JOIN 左侧存在重复列名时 sqlopt 取第一列，SQLite 报 ambiguous。
11. `SELECT *` + `GROUP BY` 按契约拒绝（SQLite 允许）。
12. 视图定义含集合运算按契约拒绝。
13. 重复列名不重命名（`a, a` vs SQLite `a, a:1`）。
14. GROUP BY 查询中窗口引用未分组列按标准 SQL 拒绝（SQLite 非标准允许）。
15. 聚合查询窗口 `ORDER BY` 允许 SELECT 别名（SQLite 报 no such column）。
16. `INSERT ... VALUES` 中窗口函数不支持（契约明确）。
17. 标量子查询 `SELECT (SELECT ...)` 不支持（既有行为）。
18. `SELECT * FROM t JOIN t2 ON ... ORDER BY id` 歧义报错（既有行为）。

## 5. 验证结果

```bash
# 格式与接口
moon fmt --check
# exit 0

moon info && git diff --stat
# 无 .mbti 变更

# 类型检查（全后端）
moon check --deny-warn --target all
# Check passed (exit 0)

# 全量测试（全后端）
moon test --deny-warn --target all
# Total tests: 247, passed: 247, failed: 0. [wasm]
# Total tests: 247, passed: 247, failed: 0. [wasm-gc]
# Total tests: 247, passed: 247, failed: 0. [js]
# Total tests: 247, passed: 247, failed: 0. [native]

# 差分一致性（release 构建）
moon build --target native --release cmd/main
python3 scripts/sqlite_conformance.py --levels O0,O7,O8
# Conformance Summary (SQLite 3.45.1 vs sqlopt O0,O7,O8 at scale=2):
# 180/180 passed (TPC-H: 12/12, Adversarial: 168/168)
```

- 新增测试：`sqlopt_round10_review_a_test.mbt` 共 4 个测试函数，全部对 `O0..O8` 做等价性断言。
- 既有测试：243 个测试全部通过，未修改任何既有断言。

## 6. 变更文件

| 文件 | 变更 |
| :--- | :--- |
| `sqlopt.mbt` | `rec_value_key` 数值规范化；`materialize_recursive_ctes` 重写（多分支/复合 base/错误语义/LIMIT-OFFSET/errdefer 恢复）；`exec_script` Explain 分支识别递归 CTE |
| `sql/parser.mbt` | `parse_opt_alias` 接受 `KwView` 隐式别名 |
| `sqlopt_round10_review_a_test.mbt` | 新增 4 个回归测试函数 |
| `docs/audits/round_10_review_a.md` | 本审计报告 |

## 7. 结论

SQL 表面实现与测试在修复上述 4 个 blocker 后通过审查：语义与 SQLite 3.45.1 差分一致（除 §4 记录的非 blocker 偏差），`O0..O8` 等价，错误路径不污染 catalog，EXPLAIN 路径完整，既有测试未被弱化。**建议合入 `round10/integration`。**
