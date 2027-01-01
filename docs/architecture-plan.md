# sqlopt 架构审查与优化计划

第一批已修正统计的使用条件，第二批已统一普通与复合 SELECT 的查询入口。后续先隔离递归工作表，再按实际收益扩展融合执行。

保留纯 MoonBit、零外部运行时依赖、四后端以及 O0–O8。O0 继续作为行式参考。第一批改动保持公开 `.mbti`、CLI 协议和 WasmGC 导出稳定。#4 REPL 仍按[原计划第 6 节](good-first-issues.md)推进，无需等待引擎重构。

## 可以借鉴的做法

| 参考 | 做法 | sqlopt 可以应用在哪里 |
| --- | --- | --- |
| [DuckDB v1.4.3 查询入口](https://github.com/duckdb/duckdb/blob/v1.4.3/src/main/client_context.cpp#L370-L415)与[执行管线](https://github.com/duckdb/duckdb/blob/v1.4.3/src/parallel/pipeline_executor.cpp#L301-L345) | 由统一的查询入口衔接逻辑规划、优化和物理规划。执行管线保留按块处理的实现。 | 让库、CLI 和 Web 共享查询流程，保留 `FixedArray`、位图和融合快路径的现有实现。 |
| [PostgreSQL 的递归 WITH](https://www.postgresql.org/docs/current/queries-with.html)与 [EXPLAIN](https://www.postgresql.org/docs/current/sql-explain.html) | 迭代使用当前工作表和中间表。显式 `EXPLAIN ANALYZE` 执行语句并提供实测统计。 | 把递归中间结果留在查询内，让普通 `EXPLAIN` 能展示递归计划，无需运行递归项。 |
| [Apache DataFusion 测试指南](https://datafusion.apache.org/contributor-guide/testing.html) | 用模块测试快速定位局部问题，用 SQLLogicTest 保持跨模块 SQL 行为回归。 | 保留现有 MoonBit 测试和 SQLite 差分，在现有门禁中补入口一致性及执行路径用例。 |

## 1. 修正物理计划对统计的信任

[Catalog](../types/types.mbt) 允许通过 `register_table` 替换同名表。修复前，[Cascades 扫描](../optimizer/cascades.mbt)和[向量化扫描](../optimizer/vectorized.mbt)通过名称和行数选用统计里的有序标记，可据此吸收范围谓词并省去排序。执行器发现当前列无序时会放弃二分扫描，已吸收的谓词和省去的排序不会自动恢复。

**已复现**。对 `t(id INT NOT NULL)` 插入 `1,2,3` 并执行 `ANALYZE t`。通过 `db.catalog.register_table` 换成同名、同列和同行数的表，插入顺序为 `3,1,2`。执行 `SELECT id FROM t WHERE id >= 2 ORDER BY id`，O0 返回 `2,3`，O4、O7、O8 返回 `3,1,2`。O4 计划是 `RangeScan(t, ..., pushed=0)` 且省略了排序。重新 `ANALYZE t` 后，四档都返回 `2,3`。

**修复**。两条路径共用 [verified_clustered_column](../optimizer/physical_properties.mbt)。统计仍可用于估算代价和选取候选列。只有当前表已有列存、行数与表及统计一致，且列存确认该列不含 NULL 并按升序排列时，规划器才使用该顺序。范围比较取当前列首值，避免换表后沿用旧列的类型。缺少依据时保留过滤和必要的排序。规划期间无需遍历数据行或构建列存。

**写入边界**。SQL 写入、`Table::insert_row` 和 `Table::insert_normalized_rows` 会使表的列存失效。直接原地改写公开的 `rows` 或缓存字段会绕过失效机制。嵌入方应通过这些方法写入，或构造新表再注册。替换后可以重跑 `ANALYZE` 刷新代价估算。

**验收**。[SQL 回归测试](../sqlopt_audit_regressions_test.mbt)覆盖替换表有无列存、无谓词排序、整数列换成有序文本列、写后未重新分析及无统计的情形。原错例在 O0–O8 均返回 `2,3`。已分析的有序表仍能使用范围扫描并省略排序。

## 2. 让查询、计划和 Web 检查复用同一流程

**修复前**，复合查询的 `EXPLAIN ANALYZE` 先优化分支用于展示，随后重新绑定、优化并执行。Web 自行组装九档计划。下方的六表连接会跳过 O0、O1，却把它们标为匹配，同时把 O8 当成自身的参考。

**查询准备**。[内部查询包](../internal/query/query.mbt)绑定一次普通 SELECT 或顶层集合运算，保存各分支计划及复合排序、截取条件。CTE 内的集合运算仍由原绑定器生成 `LSetOp`。[Database](../sqlopt.mbt) 和 CLI 使用单档入口，查询、`INSERT ... SELECT` 和 [EXPLAIN](../internal/query/explain.mbt) 复用相同的执行逻辑。脚本中的普通 `EXPLAIN` 保留简短的物理计划。准备结果仅在当前语句内使用，跨语句不缓存计划。

**九档检查**。[优化器](../optimizer/baseline.mbt)的 `optimize_all` 在一次调用内复用逻辑重写、O5/O6 的物理输入和 O7/O8 的无数据程序。每一档仍独立执行。基准继续单独调用 `optimize_bound` 和 `execute_physical` 分别计时。[检查模块](../internal/query/inspect.mbt)对 O0 和 O1 分别应用 `5e8` 代价上限，复合查询按分支估算代价之和判定。默认以 O0 为参考，跳过 O0 时以 O7 为参考。比较完整结果，只有页面预览截取 O7 的前 100 行。

[Web 桥接](../web_api/bridge.mbt)保留五个导出和原 JSON 字段类型。`reference_level` 标明参考档，`result_level` 标明预览来源。[页面](../web/index.html)按每档的 `comparison` 呈现状态。

| comparison | skipped | exact_match | 含义 |
| --- | --- | --- | --- |
| `skipped` | true | false | 只生成计划，未执行 |
| `reference` | false | true | 已执行，作为参考，仅为兼容保留布尔值 |
| `match` | false | true | 已执行，与参考结果等价 |
| `mismatch` | false | false | 已执行，与参考结果有差异 |

**结果编码**。CLI 和 Web 共用 [JSON 编码器](../internal/result_json/result_json.mbt)，按相同规则输出列名、行、错误和目录中的值。此前 Web 在编码时将小数舍入到六位，`SELECT 0.0000001, 1.23456789` 会显示为 `0, 1.234568`。现在两个入口均保留原值。非有限浮点数仍编码为 `null`，工作台的估算成本和估算行数仍保留两位小数。

**验收**。[规划次数测试](../sqlopt_round10_setops_test.mbt)通过程序编号确认两分支只编译两次。[检查测试](../internal/query/inspect_wbtest.mbt)注入 O8 结果差异，覆盖 O7 作参考、顺序敏感性和第 101 行不一致。[跨入口门禁](../scripts/query_gate.mjs)使用 Node 22 调用 WasmGC 和 native CLI，对照九档的返回值与错误，另测高精度小数、高成本分支、预览上限和跳过状态。两条单独未超限的分支合并后，若仅 O0 超限，O1 仍执行并与 O7 比较。递归 CTE 的直接检查与普通 `EXPLAIN` 的递归物化留给第三批。

## 3. 把递归工作表留在查询内

[递归实现](../sqlopt.mbt)现在临时移除用户的同名表、视图与统计，并在迭代过程中反复写共享 Catalog，最后依赖恢复逻辑。普通 `EXPLAIN` 也先调用物化流程。对递归项含运行期除零的查询，普通 `EXPLAIN` 已实测抛出 `Division by zero`。

**建议**。分离递归关系的准备和迭代。绑定时确定列与作用域，执行时仅在本次查询内替换工作表。顶层、视图和嵌套 CTE 的支持沿现有契约逐项验证。普通 `EXPLAIN` 展示计划且不开始迭代，`EXPLAIN ANALYZE` 执行并收集一次完整统计。保留行数及迭代上限、`UNION` 去重和别名行为。

**验收**。测试成功和失败后同名表、视图与统计仍可访问且保持原值。覆盖名称遮蔽、列别名、空递归、迭代上限与递归执行错误。普通 `EXPLAIN` 不触发上述除零，实际执行仍返回原错误。通过 WasmGC 的 `inspect_query_json` 直接检查递归查询。现有通过 `INSERT ... SELECT` 间接执行的用例仍保留。

## 4. 先观察执行路径，再扩展 O8

[HolisticProgram](../plan/holistic_ir.mbt) 不持有数据快照。[运行时分发](../exec/holistic.mbt)与 [O8 编译实现](../exec/holistic_o8.mbt)还要根据数据和步骤选择实际路径。现有 G01–G30 有 14 条能生成 `HolisticProgram`，这个数字只描述计划阶段，无法回答实际运行了多少条 O8 编译管线。

**建议**。先在查询级别记录实际执行路径和主要回退原因。在 `EXPLAIN ANALYZE` 与基准结果中呈现它，避免每行计数或额外的动态分发。用稳定的路径测试证明编译成功和回退各自可达。再按 SF=1/20/50 的数据选择下一项。优先测 G14 的 `COUNT(DISTINCT)`，其行执行器聚合合同涉及浮点容差。[聚合实现](../exec/executor.mbt)中的逐值查重值得单独测量，整数或字符串快路径需先锁定语义。窗口、外连接和集合运算分别评估融合价值。

**验收**。相同查询对 O0 和 SQLite 保持语义一致。记录每查询所走路径、rows、work、logical_work。对保持相同算法的 O7/O8 继续要求工作量相同。有意改变算法时单列前后证据并评审基线。规划、执行、端到端耗时和 WasmGC 体积分别记录，耗时在同机交替复测。

## 5. 随行为改动整理实现

[融合执行](../exec/holistic.mbt)和[延迟物化](../exec/latemat.mbt)包含绑定、连接内核、聚合、排序和回退。文件行数只用于导航。这两处真正的维护成本在于一项行为跨多个执行实现，修复后还需确认其它实现遵守同样契约。

**建议**。先列出谓词 3VL、连接键相等、集合去重、浮点结果比较和排序各自的契约。用真实执行入口的测试锁住这些区别，再在原包内按职责移动私有实现。语言级语义和表示相关的快路径各自保持局部性。Web、CLI、库对同一逻辑有实际复用需求时再提取模块接口，不提前增加一层通用执行器。可在后期把 TPC-H 数据生成与基准驱动整理开，保留 `Database::tpch` 兼容入口。

**验收**。优先用现有测试覆盖 NULL、NaN、正负零、跨数字类型、NULL 扩展和并列顺序。纯移动保留 `.mbti`、执行路径和确定性工作量。性能敏感的循环继续使用现有 `#valtype` 和数组布局。

## 落地顺序

| 批次 | 改动 | 可以独立验证的交付 |
| --- | --- | --- |
| 第一批 | 统计与物理属性 | 同名替换用例从错结果转绿，正常的已分析表仍使用范围扫描。 |
| 第二批 | 通用查询准备与检查 | 普通和复合 SELECT 的入口一致性测试，`EXPLAIN ANALYZE` 复用计划，Web 如实显示比较状态。 |
| 第三批 | 查询内递归关系 | 普通 `EXPLAIN` 不执行递归项，真实执行结果跨入口一致，错误后持久 Catalog 与统计不变。 |
| 第四批 | 执行路径和性能 | 先记录 O8 实际覆盖，再选一个有测量支持的候选优化。按独立提交整理相关私有实现。 |

## 审查基线与复现入口

- 隔离 MoonBit 0.1.20261218 下，`moon info`、格式及四后端类型检查通过，生成接口无变化。四后端各通过 275 项测试，CLI 四后端 release 进程门禁全过。
- `moon prove --deny-warn verified` 为 46 个目标通过。SQLite 3.45.1 差分 O0–O8 共 212 条全部通过，窗口矩阵 O0/O7/O8 各 896/896。
- `python3 -B scripts/genbench_gate.py` 通过，SF=50 的 work / logical_work 为 694,353 / 810,471，G01–G30 都保持 O7/O8 的结果和确定性工作量。宿主耗时与历史基线有提示性偏差，本次没有做同机隔离重测。

通过 native release CLI 的 `--conformance 1 O0`、`O7` 或 `O8`，以及 Web 模块的 `inspect_query_json`，分别传入同一条 SQL。

```sql
WITH RECURSIVE cnt(x) AS (
  SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 5
)
SELECT x FROM cnt ORDER BY x;
```

将下面的语句传入 `exec_script_json`。普通 `EXPLAIN SELECT 1 / 0` 返回成功，递归版本在本基线返回执行错误。

```sql
EXPLAIN WITH RECURSIVE cnt(x) AS (
  SELECT 1 UNION ALL SELECT x / (x - 1) FROM cnt WHERE x < 2
)
SELECT x FROM cnt;
```

先调用 `reset_tpch_json(2)`，再通过 `inspect_query_json` 执行下面的查询。第二批修复后，O0/O1 显示 `skipped`，O7 显示 `reference`，O8 与 O7 对比得到 `match`。

```sql
SELECT COUNT(*)
FROM lineitem l
JOIN orders o ON l.l_orderkey = o.o_orderkey
JOIN customer c ON o.o_custkey = c.c_custkey
JOIN nation n ON c.c_nationkey = n.n_nationkey
JOIN lineitem l2 ON l.l_orderkey = l2.l_orderkey AND l.l_linenumber = l2.l_linenumber
JOIN lineitem l3 ON l.l_orderkey = l3.l_orderkey AND l.l_linenumber = l3.l_linenumber;
```
