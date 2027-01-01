# `sqlopt` Good First Issues / Help Wanted 清单

> 适用版本：`v1.5.0` / `0.15.0`（Round 10，2026-12-24）
>
> 本文档整理适合新贡献者的入门任务，并与 GitHub Issues 同步。每个任务都尽量做到：**范围清晰、有明确验收标准、有可运行的验证命令、有起步提示**。认领前请先在对应 Issue 下留言，避免重复劳动。

## 快速索引

> 开发源码已实现 #37–#41。新贡献者可复核 #38 的窗口边界，或从 #4 的 CSV 输出测试开始。先看[工具链说明](audits/moonbit-native-ice.md)，再运行 `moon test README.mbt.md --deny-warn --target all`。

| Issue | 标题 | 标签 | 难度 | 主要涉及文件 |
| :--- | :--- | :--- | :---: | :--- |
| [#37](https://github.com/XinOrigin/sqlopt/issues/37) | Window functions: add `DENSE_RANK()` | `good first issue`, `enhancement` | 入门 | `sql/ast.mbt`, `sql/parser.mbt`, `plan/binder.mbt`, `exec/executor.mbt` |
| [#38](https://github.com/XinOrigin/sqlopt/issues/38) | Window functions: explicit `ROWS`/`RANGE` frame clauses | `help wanted`, `enhancement` | 中等 | `sql/ast.mbt`, `sql/parser.mbt`, `plan/binder.mbt`, `exec/executor.mbt` |
| [#39](https://github.com/XinOrigin/sqlopt/issues/39) | Expand SQLite differential conformance with Round 10 edge cases | `good first issue`, `enhancement` | 入门 | `scripts/sqlite_conformance.py`, `CONFORMANCE.md` |
| [#40](https://github.com/XinOrigin/sqlopt/issues/40) | Add runnable documentation examples for Round 10 SQL features | `good first issue`, `documentation` | 入门 | `README.mbt.md`, `docs/quickstart-zh.md`, 或新增 `docs/examples.md` |
| [#41](https://github.com/XinOrigin/sqlopt/issues/41) | Normalize CLI argv on the JS backend | `good first issue`, `bug` | 入门 | `cmd/main/main.mbt` |
| [#4](https://github.com/XinOrigin/sqlopt/issues/4) | Interactive CLI REPL + CSV import/export | `good first issue`, `enhancement`, `help wanted` | 中等 | `cmd/main/main.mbt`, 新增 CLI 测试 |
| [#8](https://github.com/XinOrigin/sqlopt/issues/8) | Contribute `sqlopt` agent skill to `moonbitlang/skills` | `documentation`, `help wanted` | 入门 | `docs/skills-pr-draft.md`（草稿已就绪） |

> 历史 Issue [#5](https://github.com/XinOrigin/sqlopt/issues/5)（conformance ≥ 60 条）已由 Round 10 的 180 条用例超额完成；新增用例请跟 [#39](https://github.com/XinOrigin/sqlopt/issues/39)。

---

## 1. `DENSE_RANK()` 窗口函数（#37）

**标签**：`good first issue`、`enhancement` ｜ **难度**：入门

### 为什么值得做

`sqlopt` 已经支持 `ROW_NUMBER()`、`RANK()` 和 `SUM/AVG/COUNT OVER`，开发分支已补齐 `DENSE_RANK()`。这是 SQL 窗口函数中最常用的排名函数之一，实现路径清晰，非常适合第一次接触 `sqlopt` 的贡献者。

### 当前实现位置

- `sql/ast.mbt`：`WindowFunc` 枚举（`RowNumber`, `Rank`, `Sum`, `Avg`, `Count`, `CountStar`）与 `WindowFunc::label` / `format`。
- `sql/parser.mbt`：`OVER (...)` 解析，`ROW_NUMBER` / `RANK` 无参数校验。
- `plan/binder.mbt`：`make_window_col` 去重与结果类型（`RowNumber`/`Rank`/`Count`/`CountStar` → `TInt`）。
- `exec/executor.mbt`：`PWindow` 执行器，`Rank` 的 peer 组循环在 `spec.func` 分支中。
- `exec/holistic_o8.mbt`：窗口计划目前回退到 O7，无需改 O8。

### 验收标准

- [ ] 解析 `DENSE_RANK() OVER ([PARTITION BY ...] [ORDER BY ...])`，拒绝 `DENSE_RANK(1)`、缺少 `OVER` 等非法形式，错误信息清晰。
- [ ] 语义：peer 组共享名次，下一组名次 **+1**（不跳号）；`ORDER BY` 沿用 `ASC NULLS LAST` / `DESC NULLS FIRST` 与稳定输入行号 tie-break。
- [ ] 覆盖 `PARTITION BY`、空分区、空输入、`NULL` 分区键、多个窗口规格、`ORDER BY` 别名/表达式、CTE/派生表、`DISTINCT`、`LIMIT/OFFSET`。
- [ ] `O0_Baseline === O1 === ... === O8_CompiledPipeline` 逐位等价。
- [ ] 新增测试（可放在 `sqlopt_round10_window_test.mbt` 或新建 `sqlopt_round10_dense_rank_test.mbt`）。
- [ ] 在 `scripts/sqlite_conformance.py` 增加至少 1 条 `A` 系列用例，并重新生成 `CONFORMANCE.md`。
- [ ] `moon fmt --check && moon check --deny-warn --target all && moon test --deny-warn --target all` 通过。
- [ ] `moon prove --deny-warn verified` 仍通过（可选：新增 `window_dense_rank_advance` 定理）。

### 起步提示

1. 在 `WindowFunc` 增加 `DenseRank`，并更新 `label` / `format` / `window_func_to_agg`（若需要）。
2. `plan/binder.mbt` 中 `DenseRank` 的结果类型为 `TInt`。
3. `exec/executor.mbt` 中复用 `Rank` 的 peer 组循环，但把 `rank = window_rank_next(rank, end - pos)` 改为 `rank = rank + 1`（注意溢出边界，可加一个已验证 helper）。
4. 参考现有 `sqlopt_round10_window_test.mbt` 的 `r10w_assert_equiv_all` 模式写 `O0..O8` 等价测试。

---

## 2. 显式窗口帧 `ROWS` / `RANGE BETWEEN ...`（#38）

**标签**：`help wanted`、`enhancement` ｜ **难度**：中等

### 为什么值得做

发布版 `0.15.0` 的窗口聚合只支持 SQL 默认帧：无 `ORDER BY` 时整个分区，有 `ORDER BY` 时 `RANGE UNBOUNDED PRECEDING AND CURRENT ROW`（peer 组累积）。真实分析查询经常需要 `ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING`、`RANGE BETWEEN ...` 等显式帧。这个任务会同时锻炼解析器、绑定器和执行器，适合想深入 SQL 语义的贡献者。

### 范围

- **解析/AST**：支持 `ROWS` 与 `RANGE` 帧，边界包括 `UNBOUNDED PRECEDING`、`<n> PRECEDING`、`CURRENT ROW`、`<n> FOLLOWING`、`UNBOUNDED FOLLOWING`；拒绝非法组合（如起始 `UNBOUNDED FOLLOWING`、`CURRENT ROW` 起始配 `PRECEDING` 结束、负偏移等）。
- **绑定**：帧子句只允许用于聚合窗口函数（`SUM`/`AVG`/`COUNT`），对 `ROW_NUMBER`/`RANK`/`DENSE_RANK` 报清晰错误；保留现有位置限制。
- **执行**：实现 `ROWS`（物理行偏移）与 `RANGE`（按排序键值/peer 偏移，覆盖 SQLite 支持的数值/字符串键）的帧求值；保持 `NULL` 排序与稳定 tie-break。
- **验证**：`O0..O8` 逐位等价；新增 SQLite 差分用例；可选新增帧边界定理（`0 <= start <= end <= part_len`）与运行时交叉验证。

### 验收标准

- [x] `SUM(v) OVER (ORDER BY k ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING)` 与 SQLite 3.45.1 一致。
- [x] `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW` 与现有默认 peer 语义一致。
- [x] 测试覆盖 `ROWS`/`RANGE`、`UNBOUNDED`/`N PRECEDING`/`FOLLOWING`、`NULL`、空分区、非法帧、`O0..O8` 等价。
- [x] 在 `scripts/sqlite_conformance.py` 增加用例并重新生成 `CONFORMANCE.md`。
- [x] `moon fmt --check && moon check --deny-warn --target all && moon test --deny-warn --target all` 通过。

### 本地复核

`sql/window_frame.mbt` 解析边界，`plan/binder.mbt` 检查偏移排序键并去重，`optimizer/window.mbt` 传递帧，`exec/window_frame.mbt` 执行滑动聚合。改动共享的同值组逻辑时同时回归 #37。

```bash
moon test sqlopt_round10_window_frame_test.mbt --deny-warn --target all
moon build cmd/main --target native --release
python3 -B scripts/window_frame_gate.py
```

SQLite 3.45.1 的 896 组边界矩阵单独运行，未计入 [212 条常规差分](../CONFORMANCE.md)。常规差分 A189–A200 覆盖显式窗口帧。矩阵使用 32 测试超出 12 行分区的偏移。SQLite 对部分巨大 `FOLLOWING` 偏移耗时过长，`INT32_MAX` 由 MoonBit 测试与边界契约覆盖。

---

## 3. 扩展 SQLite 差分一致性用例（#39）

**标签**：`good first issue`、`enhancement` ｜ **难度**：入门

### 为什么值得做

`sqlopt` 的核心工程纪律是“每个优化都必须与独立预言机一致”。发布版 `scripts/sqlite_conformance.py` 有 180 条用例（12 条 TPC-H + 168 条 `A01`–`A168`），但 Round 10 新增的窗口函数、`RIGHT`/`FULL`/`NATURAL JOIN`、视图、`INSERT ... SELECT`、`IN`-list、`LIKE` 前缀、`IS NULL`、Top-K 等仍有大量边界可以补充。这个任务不需要改引擎代码，适合熟悉 SQL 语义的贡献者。

### 建议覆盖（至少 20 条）

- **窗口函数**：`NULL` 分区键、并列/peer 组、空输入、`DESC` 排序、多个窗口规格、窗口 + `DISTINCT`/`LIMIT/OFFSET`、`SUM/AVG/COUNT` 遇 `NULL`。
- **外连接**：`RIGHT JOIN` / `FULL OUTER JOIN` + `USING`、`NULL` 键、重复键、空表、`ON` vs `WHERE` 过滤、链式连接。
- **视图与 DML**：`CREATE VIEW`（列名表、嵌套视图、实时重算）、`INSERT ... SELECT`（列名表、聚合、自插入、0 行、约束错误）。
- **优化器规则**：大 `IN` 列表（重复/负数/`NULL`/`NaN`）、`LIKE 'prefix%'`（`0xFFFF`/emoji/反斜杠/下划线）、`IS NULL`/`IS NOT NULL` 跨 64 行位图边界、Top-K（`OFFSET`/负 `OFFSET`/浮点键）。
- **其他**：`NATURAL JOIN`、`WITH` 列别名、`UNION DISTINCT`、`WITH RECURSIVE` 的终止与边界、重复列名、CLI JSON 转义。

### 验收标准

- [ ] 新增至少 20 个 `QueryCase`，使用稳定 ID（如 `A169`–`A188`），每条有清晰的 `category` / `title`。
- [ ] `python3 scripts/sqlite_conformance.py --levels O0,O7,O8 --markdown-report CONFORMANCE.md` 全部通过（目标 ≥ 200/200）。
- [ ] `CONFORMANCE.md` 已重新生成；浮点漂移仍在 `1e-9` 内。
- [ ] 不删除、不弱化任何既有用例。

### 验证命令

```bash
moon build cmd/main --target native --release
python3 scripts/sqlite_conformance.py --levels O0,O7,O8 --markdown-report CONFORMANCE.md
```

### 起步提示

- 在 `scripts/sqlite_conformance.py` 中搜索 `qid="A200"`，从下一个空闲编号追加 `QueryCase`。
- 若 SQLite 与 `sqlopt` 的 `NULL` 排序约定不同，使用 `sqlite_sql` 字段对齐（参考现有 `A120`/`A128`/`A129`）。
- 先跑 `--levels O0` 快速定位语义差异，再跑 `O0,O7,O8` 验证优化器等价。

---

## 4. 可运行的文档示例（#40）

开发分支已将原先的 `nocheck` 片段改成[六个独立测试](../README.mbt.md#sql-examples-you-can-run)，另有一个快速入门测试。

**标签**：`good first issue`、`documentation` ｜ **难度**：入门

### 为什么值得做

Round 10 新增了大量 SQL 表面（窗口函数、视图、`INSERT ... SELECT`、`RIGHT`/`FULL`/`NATURAL JOIN`、`WITH` 列别名、`UNION DISTINCT`、优化器规则），但文档中的可运行示例还主要集中在 v1.4.0 的特性。补充 `mbt check` / `moon test` 可验证的示例，能让新用户直接复制运行，也能防止文档与实现漂移。

### 范围

- 为以下特性增加小而确定的示例（MoonBit `mbt check` 代码块或经 CLI 验证的 SQL 片段）：
  - 窗口函数：`ROW_NUMBER`、`RANK`、`SUM/AVG/COUNT OVER`（分区/排序/并列/`NULL`）。
  - `CREATE VIEW`（含列名表）与 `INSERT ... SELECT`。
  - `RIGHT JOIN`、`FULL OUTER JOIN`、`NATURAL JOIN`、`JOIN ... USING`。
  - `WITH` 列别名、`UNION DISTINCT`、`UNION ALL`。
  - 优化器规则：大 `IN` 列表、`LIKE 'prefix%'`、`IS NULL`、Top-K `ORDER BY ... LIMIT`。
- 优先扩展 `docs/quickstart-zh.md` 和/或 `README.mbt.md`（与文档负责人协调，避免重复修改）；如果内容较多，可新增 `docs/examples.md`。
- 示例保持确定性，附带预期输出或断言。

### 验收标准

- [ ] 放在 `README.mbt.md` 或测试文件中的 MoonBit 示例能在 `moon test --deny-warn --target all` 中编译并运行。
- [ ] 纯 SQL 片段已用 `sqlopt` 验证，必要时与 SQLite 3.45.1 对齐。
- [ ] 不引入过期的版本号/计数。
- [ ] `moon fmt --check && moon check --deny-warn --target all && moon test --deny-warn --target all` 通过。

### 起步提示

- 参考 `README.mbt.md` 顶部的 `mbt check` 代码块与 `docs/quickstart-zh.md` 的章节结构。
- 如果新增 `docs/examples.md`，记得在 README/文档索引中链接（与文档负责人协调）。

---

## 5. JS 后端 CLI 参数归一化（#41）

**标签**：`good first issue`、`bug` ｜ **难度**：入门

### 为什么值得做

`docs/audits/round_10_backend_audit.md` §3 发现：在 JS 后端，`@env.args()` 返回 `process.argv`（包含 `node` 可执行文件和脚本路径），而 native/wasm/wasm-gc 返回 `[program, ...args]`。因此直接 `moon run cmd/main --target js -- --conformance ...` 时子命令不会命中。这是一个范围很小的 CLI 修复，适合第一次改 MoonBit 代码的贡献者。

`normalize_cli_args` 的测试覆盖了 JS 参数处理，包括 `--dump-tpch` 和 `--conformance`。

### 范围

- 在 `cmd/main/main.mbt` 增加 `#cfg(target="js")` 的参数归一化 helper，使 CLI 参数列表从第一个用户参数开始。
- 保持 native/wasm/wasm-gc 行为不变。
- 如可行，为纯 helper 增加回归测试；在审计/文档中记录行为。

### 验收标准

- [ ] `moon run cmd/main --target js -- --dump-tpch 1` 输出与 native 相同形状的 JSON。
- [ ] `moon run cmd/main --target js -- --conformance 1 O7 "SELECT 1"` 能进入子命令处理。
- [ ] `moon test --deny-warn --target all` 通过。
- [ ] 不改变库 API 与 WasmGC 浏览器桥。

### 起步提示

- 先看 `cmd/main/main.mbt` 的 `fn main` 与 `@env.args()` 使用位置。
- 可用 `#cfg(target="js")` 条件编译一个 `normalize_cli_args` 函数；注意 `moon run` 与直接 `node main.js` 两种调用方式。

---

## 6. 已有任务：CLI REPL + CSV（#4）

**标签**：`good first issue`、`enhancement`、`help wanted` ｜ **难度**：中等

Issue [#4](https://github.com/XinOrigin/sqlopt/issues/4) 已经定义了完整范围：

- 子命令：`sqlopt repl`、`sqlopt bench`、`sqlopt demo`、`sqlopt version`；
- REPL 点命令：`.tables`、`.schema [table]`、`.read <file.sql>`、`.import <file.csv> <table>`、`.mode csv|table`、`.quit`；
- 非交互模式：`sqlopt query --csv "SELECT ..."`；
- CSV 解析/引号处理与 REPL 命令分发的测试。

### 建议分四次评审

| 顺序 | 范围 | 验收 |
| --- | --- | --- |
| 1 | 在 `cmd/main/main.mbt` 的 `normalize_cli_args` 后识别命令。先让 `query --csv` 调用 `Database::query`，保留无参数基准及现有标志 | 缺参时不进入基准。用 `cmd/main/main_wbtest.mbt` 对照 JS 与 native 参数 |
| 2 | 将非交互输出独立成纯 MoonBit 模块，按 `QueryResult.columns` 和行位置写 CSV | 用 Python `csv.reader` 复核重复列名、逗号、双引号、换行、中文、NULL、空串和浮点精度。空结果保留表头 |
| 3 | 在独立的 REPL 实例中维护同一个 `Database`，先交付 `.tables` 和 `.schema [table]`，再加模式和退出命令 | 连续执行建表、查询、失败语句、查结构，验证状态和输出顺序。测试输入通过字符串注入 |
| 4 | 分离 CSV 解析器与文件读取，接入 `.read` 和 `.import` | 对照 Python `csv` 模块验证跨行字段、CRLF、畸形引号和列数错误。验证失败导入不会保留部分行 |

先运行 `moon test cmd/main --deny-warn --target all`。涉及命令分发时复核 #41 的 JS 冒烟和已有 `--conformance` 协议。文件输入依赖单独评审，避免给库 API 引入额外依赖。

---

## 7. 已有任务：`moonbitlang/skills` 技能（#8）

**标签**：`documentation`、`help wanted` ｜ **难度**：入门

Issue [#8](https://github.com/XinOrigin/sqlopt/issues/8) 跟踪向 `moonbitlang/skills` 提交 `sqlopt` agent skill。Round 10 W4-04 已准备草稿 [`docs/skills-pr-draft.md`](skills-pr-draft.md)，包含：

- 拟提交的 `skills/sqlopt/SKILL.md`（frontmatter + 精简使用/验证指南）；
- 上游 PR 标题与正文；
- 本地验证命令与检查清单。

**下一步**：审阅草稿后，从 fork 向 `moonbitlang/skills` 提交 PR（当前账号对上游仓库只有只读权限，需 fork 或由维护者协助）。

---

## 认领与提交 PR 检查清单

1. 在对应 Issue 下留言说明认领与大致方案；如有疑问先讨论再动手。
2. 从最新 `main`（或当前开发分支）创建分支，保持改动聚焦在 Issue 范围内。
3. 不要修改既有测试来“让它通过”；新增测试覆盖新行为与边界。
4. 提交前运行：

```bash
moon fmt --check
moon info && git diff --exit-code -- '*.mbti'
moon check --deny-warn --target all
moon test --deny-warn --target all
moon prove --deny-warn verified          # 若改动涉及 verified/ 或优化器不变量
moon build cmd/main --target native --release
python3 scripts/sqlite_conformance.py --levels O0,O7,O8   # 若改动 SQL 语义/优化器
python3 -B scripts/window_frame_gate.py                  # 若改动窗口函数
python3 scripts/genbench_gate.py                          # 若改动优化器/执行器
```

5. PR 描述中写清：动机、改动文件、测试/验证命令与结果、是否影响 `O0..O8` 等价性。
6. 如果新增了 `moon prove` 定理，请同时更新 `docs/walkthrough.md` 或相关文档中的计数（与文档负责人协调）。

---

## 维护说明

- 本清单与 GitHub Issues 同步维护；新增 `good first issue` / `help wanted` 时请更新顶部索引表。
- 如果某个 Issue 已被解决，请关闭 Issue 并在此处标注（或移除条目）。
- 历史任务（如 #5）如已超额完成，保留链接并注明后续任务，避免新贡献者重复劳动。
