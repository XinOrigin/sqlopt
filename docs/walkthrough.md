# `sqlopt` 技术 walkthrough：从 SQL 到 9 阶优化、形式化证明与差分验证

> 适用版本：`v1.5.0` / `0.15.0`（Round 10，2026-12-24）
>
> 本文面向想深入理解或参与 `sqlopt` 的 MoonBit 开发者、数据库学习者和优化器爱好者。下列数字为发布版快照。开发源码的新增窗口功能和复核命令见第 4 节。
>
> - `moon test --deny-warn --target all`：**248/248 × 4 后端 = 992** 次测试执行全部通过
> - `moon prove --deny-warn verified`：**92 goals proved**（44 个生产直连定理函数，0 超时）
> - `MOON_PROVE_PRELUDE_OVERRIDE=.../prelude_proof_machine_int moon prove --deny-warn verified`：**116 proved / 9 timeout**（共 125 goals）
> - `python3 scripts/sqlite_conformance.py --levels O0,O7,O8`：**180/180**（12 条 TPC-H + 168 条对抗式用例 `A01`–`A168`）
> - `scripts/genbench_gate.py`：**G01–G30** 反过拟合门禁，`O7 === O0` 且 `O8` 与 `O7` 的确定性 `work`/`logical_work` 逐查询一致
>
> 配套阅读：[`DESIGN.md`](../DESIGN.md)、[`BENCHMARK.md`](../BENCHMARK.md)、[`CONFORMANCE.md`](../CONFORMANCE.md)、[`docs/quickstart-zh.md`](quickstart-zh.md)、[`docs/good-first-issues.md`](good-first-issues.md)、[`docs/skills-pr-draft.md`](skills-pr-draft.md)。

---

## 0. 全景：一条 SQL 的旅程

`sqlopt` 是一个**零外部依赖、纯 MoonBit** 的分析型 SQL 查询优化器与列式向量化执行引擎，支持 `wasm-gc`、`wasm`、`js`、`native` 四个后端。它把一条 SQL 文本依次经过：

```mermaid
flowchart LR
  SQL["SQL 文本"] --> Lex["sql/: 流式 LL(1) Lexer + Pratt Parser"]
  Lex --> Bind["plan/: Binder + #valtype ColId/RelSet"]
  Bind --> R1["O1_Rewrite: 6 态 NullAbs + 子查询解嵌套 + 下推"]
  R1 --> R3["O3_DPhypCBO: 列式 ANALYZE + 超图 DPhyp"]
  R3 --> R4["O4_Cascades: 自顶向下 Memo + OrderSpec + B&B"]
  R4 --> R5["O5/O6: #valtype Arena + SWAR + ZoneMap + ColIndex"]
  R5 --> R7["O7_HolisticFusion: 位掩码优化 + HolisticProgram 推送 IR"]
  R7 --> R8["O8_CompiledPipeline: 扁平 #valtype CStep/CPred 编译管线"]
  R8 --> Exec["exec/: 融合推送 / LateMat / SWAR / 行参考执行器"]
  Stats["stats/: 无排序列式 ANALYZE（MCV + 16 桶直方图）"] -.-> R3
  Stats -.-> R4
  Prove["verified/: moon prove（Why3 + Z3）"] -.-> R1
  Prove -.-> R3
  Prove -.-> R4
  Prove -.-> Exec
```

九个优化级别（`OptLevel`）是渐进式、可独立对比的：

| 级别 | 核心思想 | 主要实现 |
| :--- | :--- | :--- |
| `O0_Baseline` | 词法顺序 `NestedLoopJoin` 参考实现（语义 oracle） | `optimizer/baseline.mbt`、`exec/executor.mbt` |
| `O1_Rewrite` | 6 态 `NullAbs`、`EXISTS`/`IN`/`NOT EXISTS` 解嵌套、常量折叠、谓词下推、列裁剪 | `optimizer/rewrite.mbt` |
| `O2_Physical` | 规范化 `Int`/`Float` 键哈希、小表构建 `PHashJoin`、流式 `Semi`/`Anti` | `optimizer/physical.mbt` |
| `O3_DPhypCBO` | MCV + 16 桶等深直方图、`DPhyp` 超图稠密连接枚举、Bloom64 运行时过滤 | `stats/`、`optimizer/dphyp.mbt` |
| `O4_Cascades` | Columbia/Cascades 自顶向下 `Memo`、`OrderSpec` 属性传播、分支定界剪枝 | `optimizer/cascades.mbt` |
| `O5_Vectorized` | `#valtype` 扁平数组 Arena、进位涟漪 `DPhyp`、64-bit SWAR 列式执行 | `optimizer/vectorized.mbt`、`exec/columnar.mbt` |
| `O6_LateMat` | `SelBatch` 延迟物化、64 行 ZoneMap、`ClusteredCSR`、`FAffineMul`、死槽裁剪 | `exec/latemat.mbt`、`types/columnar_store.mbt` |
| `O7_HolisticFusion` | 无数据 `HolisticProgram` IR、`LProbePK`、自适应 `UnclusteredCSR`、有序 `StrCol` 字典 | `plan/holistic_ir.mbt`、`exec/holistic.mbt` |
| `O8_CompiledPipeline` | 把 `HLinearStep`/`HBoundPred` 编译为扁平 `#valtype` `CStep`/`CPred` 数组 | `exec/holistic_o8.mbt` |

一个最小可运行示例（与 `README.mbt.md` 的 `mbt check` 代码块一致）：

```moonbit
let db = @sqlopt.Database::new(level=O7_HolisticFusion)
let _ = db.exec_script(
  "CREATE TABLE departments (id INT NOT NULL, name TEXT NOT NULL);" +
  "CREATE TABLE employees (id INT NOT NULL, dept_id INT, salary FLOAT, bonus FLOAT);" +
  "INSERT INTO departments VALUES (1, 'Optimizer'), (2, 'Storage'), (3, 'Unstaffed');" +
  "INSERT INTO employees VALUES " +
  "  (101, 1, 210.0, 30.0)," +
  "  (102, 1, 190.0, NULL)," +
  "  (103, 2, 175.0, 15.0);" +
  "ANALYZE;",
)
let sql =
  #|SELECT d.name, COUNT(*) AS staff, SUM(e.salary + COALESCE(e.bonus, 0.0)) AS total_comp
  #|FROM departments d
  #|LEFT JOIN employees e ON d.id = e.dept_id
  #|WHERE e.salary > 100.0
  #|GROUP BY d.name
  #|ORDER BY total_comp DESC
let r0 = db.query_with_level(sql, O0_Baseline)
let r7 = db.query_with_level(sql, O7_HolisticFusion)
assert_true(@types.results_equiv(r0, r7, ordered=true))
let plan_text = db.explain(sql, level=O7_HolisticFusion)
assert_true(plan_text.contains("INNER JOIN"))
assert_true(plan_text.contains("HolisticPushPipeline"))
```

下面按子系统拆开讲：为什么这样设计、关键数据结构、正确性边界、如何验证，以及如何扩展。

---

## 1. 6 态 `NullAbs`：安全地把 `LEFT JOIN` 提升为 `INNER JOIN`

### 1.1 问题

外连接会阻止谓词下推、连接重排和很多物理优化。但很多 `LEFT JOIN` 在 `WHERE` 中带有会拒绝 `NULL` 的条件，例如：

```sql
SELECT d.name, COUNT(*)
FROM departments d
LEFT JOIN employees e ON d.id = e.dept_id
WHERE e.salary > 100.0
GROUP BY d.name
```

对于未匹配的 `departments` 行，`e.salary` 被补 `NULL`，`NULL > 100.0` 的结果是 `UNKNOWN`，`WHERE` 只保留 `TRUE`，所以这些行必然被过滤掉。因此这个 `LEFT JOIN` 可以安全地改写为 `INNER JOIN`。

难点在于：SQL 是三值逻辑（`TRUE` / `FALSE` / `UNKNOWN`），`NOT`、`AND`、`OR`、`BETWEEN`、`IS NULL`、`COALESCE` 组合后，简单看“是否引用了右表列”会误判。`sqlopt` 用一个**6 态抽象解释**来精确判断“当右表列全为 `NULL` 时，谓词是否可能为 `TRUE`”。

### 1.2 抽象域

`optimizer/rewrite.mbt` 中的 `eval_null_abs` 返回 0–5：

| 编码 | 状态 | 含义（右表列全为 `NULL` 时） |
| :---: | :--- | :--- |
| 0 | `AlwaysNull` | 表达式必为 `NULL` |
| 1 | `AlwaysTrue` | 谓词必为 `TRUE` |
| 2 | `AlwaysFalse` | 谓词必为 `FALSE` |
| 3 | `AlwaysUnknown` | 谓词必为 `UNKNOWN` |
| 4 | `NeverTrue` | 谓词只可能是 `FALSE` 或 `UNKNOWN`（即 `{False, Unknown}`） |
| 5 | `MayVary` | 可能为 `TRUE`，不能提升 |

`NeverTrue` 是第 6 个状态，也是 Round 8 审计发现的关键修复：早期 5 态实现把 `NOT(NeverTrue)` 错误地当成 `AlwaysTrue`，但 `NOT(UNKNOWN)` 仍是 `UNKNOWN`，不能保证为 `TRUE`。因此 `null_abs_not(4) = 5`（`MayVary`），而不是 `1`。

四个格转移函数（`null_abs_not` / `null_abs_and` / `null_abs_or` / `null_abs_is_falsy`）都在 `verified/invariants.mbt` 中针对具体 ANSI 3VL 语义做了 Z3 证明（`null_abs_matches` 谓词在 `verified/specs.mbtp`）。生产代码直接调用 `@verified.null_abs_*`，而不是复制一份逻辑。

### 1.3 实现与快速路径

- `eval_null_abs(expr, null_bits, null_mask_opt)`：对 `Lit`、`Col`、`Unary`、`Binary`、`InList`、`Coalesce` 等递归求值。
- 当 `max_cid < 63` 时，用单个 `UInt64` 寄存器 `null_bits` 表示“哪些列被置为 `NULL`”，避免分配 `FixedArray[Bool]`；超过 63 列才回退到 `null_mask_opt`。
- `is_null_rejecting(pred, nullable_schema)`：判断谓词在右表全 `NULL` 时是否**不可能为 `TRUE`**；`null_abs_is_falsy` 对 `AlwaysNull`（0）、`AlwaysFalse`（2）、`AlwaysUnknown`（3）、`NeverTrue`（4）返回 `true`，只有这些“非真”状态才允许提升。
- `pushdown_predicates_fast` 在把 `WHERE` 谓词下推经过 `LJoin(kind=Left)` 时，调用 `is_null_rejecting`；若成立，就把 `Left` 改成 `Inner`，再继续下推。
- `rewrite_and_pushdown_fast` 是 `O7`/`O8` 的快速入口：结构共享（`physical_equal`）、位掩码传递闭包、`LIKE` 前缀重写、谓词下推、列裁剪、`Semi`/`Anti` 下推一次完成。

### 1.4 正确性边界（容易踩的坑）

| 查询片段 | 结果 | 原因 |
| :--- | :--- | :--- |
| `WHERE e.salary > 100.0` | 提升为 `INNER JOIN` | 比较运算在 `NULL` 上为 `UNKNOWN`，`NeverTrue` |
| `WHERE e.b IS NULL` | **不**提升 | 补 `NULL` 的行会让 `IS NULL` 为 `TRUE` |
| `WHERE e.b IS NOT NULL` | 提升 | 补 `NULL` 的行 `IS NOT NULL` 为 `FALSE` |
| `WHERE NOT (e.b BETWEEN 1 AND 2)` | **不**提升 | `BETWEEN` 在 `NULL` 上为 `UNKNOWN`，`NOT UNKNOWN = UNKNOWN`，`MayVary` |
| `WHERE e.b = 1 OR e.b IS NULL` | **不**提升 | `OR` 可能为 `TRUE` |
| `WHERE COALESCE(e.b, 0) = 0` | **不**提升 | `COALESCE` 把 `NULL` 变成 `0`，可能为 `TRUE` |
| `WHERE e.b = 1 AND e.c > 0` | 提升 | 两个合取项都 `NeverTrue`，`AND` 仍 `NeverTrue` |

这些边界在 `sqlopt_audit_regressions_test.mbt`、`sqlopt_round1_test.mbt`、`sqlopt_round5_test.mbt`、`sqlopt_round10_isnull_test.mbt` 中都有回归测试。

### 1.5 子查询解嵌套

同一套重写器还负责：

- 关联 `EXISTS` / `NOT EXISTS` → `SemiJoin` / `AntiJoin`；
- 非关联 `IN` / 可证明非空的 `NOT IN` → `SemiJoin` / `AntiJoin`；
- `TFloat` 的 `NaN` 保护：`NOT IN` 只有在子查询列可证明非空且无 `NaN` 时才解嵌套；
- 多级嵌套时检查 `OuterCol` 是否属于当前直接外层，避免误绑定祖父层列。

---

## 2. `DPhyp`：超图上的稠密连接枚举

### 2.1 为什么不是左深树

对于多表连接，左深树只枚举 `(((A ⋈ B) ⋈ C) ⋈ D)` 这类形状；但分析型查询经常需要**稠密树（bushy tree）**，例如先分别连接两个小维表，再与事实表连接。`DPhyp`（Moerkotte & Neumann）在超图上枚举**连通子图与其补集**，只生成有连接谓词约束的划分，避免枚举笛卡尔积。

### 2.2 超图模型

- 顶点：每个基表/子计划是一个顶点，用 64-bit `RelSet` 位图表示（`plan/plans.mbt`）。
- 边：二元连接谓词 `a.x = b.y` 产生一条无向边。
- 超边：涉及 3 个及以上关系的谓词（如 `a.x + b.y = c.z`）会被拆成规范二分划分 `(U, R \ U)`，保证每个无序划分只出现一次。
- 常量谓词（`deg == 0`）和单表谓词（`deg == 1`）分别挂到根过滤和对应叶子上。

`optimizer/dphyp.mbt` 的核心流程：

1. `infer_transitive_predicates` 做等价类闭包（`a = b AND b = c => a = c`）。
2. 把谓词按涉及的关系数分类，构建 `edges` 与 `preds`。
3. `solve_dphyp_join_cluster` 从高位顶点开始调用 `emit_csg` / `enumerate_csg_rec` / `emit_csg_cmp`，维护 `dp : Map[RelSet, (PhysicalPlan, Schema)]`。
4. 若超图不连通（显式 `CROSS JOIN` 组件），按估计基数升序合并连通分量，再 `emit_csg_cmp` 构造完整计划。
5. 最后把常量谓词包在根 `PFilter` 上。

### 2.3 代价模型与统计

`stats/stats.mbt` 的 `analyze_table` 直接在无装箱列式存储上收集：

- 精确行数、NDV、NULL 数；
- Top-K MCV（Most Common Values）；
- 16 桶等深直方图（`histogram`）；
- 物理有序标志 `is_sorted_asc`。

列式存储 `types/columnar_store.mbt` 同时维护 64 行块 ZoneMap / Bloom 摘要、每列 `ColIndex`（`DenseIdentityPK` / `UniqueDirect` / `MultiCSR`）、有序 `StrCol` 字典与 `ClusteredCSR` 偏移目录，供 `O5`–`O8` 的扫描、连接与聚合直接使用。

选择率估计在 `stats/cardinality.mbt` 中完成：区间谓词先融合 `col >= lo AND col <= hi` 再插值；连接基数用 `@verified.containment_join_card` 与 `@verified.semi_join_card_bound` 做有界估计。`O3` 还会在运行时构造 Bloom64 / min-max 过滤器，减少探测侧无效行。

### 2.4 `O5` 的进位涟漪枚举

`optimizer/vectorized.mbt` 把 `Map[RelSet, Int32]` 换成直接索引的 `FixedArray[Int32]` Arena（`1 << k` 槽），并用二补码技巧枚举非空子集：

```text
sub = (sub - nb) & nb
```

配合 `adj_mask` 位并行邻域和 `col_eq_root` Union-Find，规划阶段不再为每个子集分配数组。`VecArenaCtx` 与 `VecMemoGroup` / `VecWinner` 是 `O5`/`O6`/`O7` 共用的扁平 Memo 结构。

### 2.5 如何验证

- `sqlopt_round3_test.mbt` 用**穷举所有 bushy 划分的 `2^k` 子集 DP** 作为最优性 oracle，对链、星、环、超边形状比较 `DPhyp` 与穷举代价；同时跑 150 条 QuickCheck 差分查询（`O3 === O0`）。
- `sqlopt_round5_test.mbt` 验证 `O5` 与 `O4` 的 `memo_groups` / `memo_exprs` 结构一致，并覆盖 3 路超边 `a.x + b.y = c.z`。
- `sqlopt_round10_joins_test.mbt` / `sqlopt_round10_fulljoin_test.mbt` / `sqlopt_round10_natural_test.mbt` 覆盖 `RIGHT` / `FULL` / `NATURAL` 连接在 `O0..O8` 的逐位等价。

---

## 3. Cascades：自顶向下的属性驱动 `Memo`

### 3.1 Memo 与等价组

`optimizer/cascades.mbt` 实现 Columbia/Cascades 风格的 `Memo`：

- `MemoGroup` 表示一个等价的关系子集（`RelSet`）；
- `MemoExpr` 表示组内的一个逻辑/物理表达式（叶子、连接、多方向连接）；
- 每个组按 `OrderSpec`（要求的输出顺序）缓存 `Winner` 或 `FailedUpperBound`，遵循 Shapiro 的 sound branch-and-bound memoization 纪律；
- `CascadesPlanResult` 返回 `physical`、`schema`、`delivered_order`、`memo_groups`、`memo_exprs`、`tasks_explored`、`branches_pruned`。

### 3.2 属性传播：`OrderSpec`

物理属性从根向叶子传播：

1. `LLimit` 把 `limit_hint` 向下传，让 `PSort` 可以退化为 Top-K 堆（`exec/round10_topk.mbt`）。
2. `LSort` 产生 `req_order`，要求子节点按指定键有序。
3. `LAggregate` 在 `req_order` 覆盖分组键时选择 `PStreamAggregate`（零哈希、流式），否则选择 `PHashAggregate`。
4. `LJoin` 在左右输入都满足连接键顺序时选择零排序 `PMergeJoin`，否则 `PHashJoin`；`Semi`/`Anti`/`Left` 也支持 merge join。
5. `LScan` 在 `ANALYZE` 验证了 `is_sorted_asc && null_count == 0 && ts.row_count == tbl.row_count()` 时，生成 `ClusteredScanRange`，用 $O(\log N)$ 二分查找定位扫描窗口，并吸收范围谓词。

`order_satisfies` 在判断顺序是否满足时，会利用等值连接列的等价类（`col_in_same_eq_class`）做等价替换。

### 3.3 分支定界剪枝

`verified_join_prune` 与 `verified_sort_prune` 把浮点代价缩放为整数后调用：

- `@verified.cascades_prune_is_sound`：全称量化证明“若 `lb_l + lb_r + min_loc >= best_ub`，则任何使用该划分的方案都不会优于当前最优上界”；
- `@verified.order_sort_prune_is_sound`：顺序感知剪枝的可靠性。

`enable_pruning` 可关闭剪枝用于对照测试；`sqlopt_round4_test.mbt` 验证 `pruned === unpruned` 的代价完全一致，并检查 7 表连接上的搜索剪枝比例。

### 3.4 陈旧统计安全

`ClusteredScanRange` 只在 `ts.row_count == tbl.row_count()` 时生效。`INSERT` 之后如果未重新 `ANALYZE`，行数不匹配会立即使范围扫描失效，避免“用旧统计做二分查找”导致漏行。`sqlopt_round4_test.mbt` 有专门的 stale-stats 回归测试。

### 3.5 `O5`–`O7` 的演进

- `O5` 用 `VecArenaCtx` 替代 `Map`，并保留 `OrderSpec` 传播；
- `O6` 在物理计划上标记列式执行，加入 `SelBatch` 延迟物化、ZoneMap、`ClusteredCSR`；
- `O7` 的 `optimize_holistic` 复用同一套 Memo，但把 `build_cascades_memo_ctx` 抽出来让 `[]` 与 `stream_req` 共享一次 Memo 构建（`Audit-4-Bug-1`），并在扫描/连接上启用 `LProbePK`、`LProbeUnclusteredCSR`、`PStrCmp` 等融合步骤。

---

## 4. 窗口函数与显式帧

Round 10 引入了窗口函数框架。下面的例子可在发布版运行。开发源码另有 `DENSE_RANK` 和显式窗口帧。

```sql
SELECT
  id,
  ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC) AS rn,
  RANK()       OVER (PARTITION BY grp ORDER BY k ASC) AS rk,
  SUM(v)       OVER (PARTITION BY grp ORDER BY k ASC) AS running_sum,
  AVG(v)       OVER (PARTITION BY grp)                AS part_avg,
  COUNT(*)     OVER (PARTITION BY grp)                AS part_cnt
FROM t
ORDER BY id;
```

### 4.1 解析与绑定

- `sql/ast.mbt`：`WindowFunc` 枚举包含 `RowNumber`、`Rank`、`DenseRank`、`Sum`、`Avg`、`Count`、`CountStar`；`Expr::Window(func~, arg~, partition_by~, order_by~, frame~)`。
- `sql/parser.mbt` 解析分区和排序。`sql/window_frame.mbt` 只在帧位置识别关键字。省略 `BETWEEN` 时末端默认为 `CURRENT ROW`。三个排名函数都不带参数，绑定时拒绝显式帧。
- `plan/binder.mbt`：
  - 位置限制：窗口函数只允许出现在 `SELECT` 列表、`ORDER BY`（以及派生表/CTE 的 `SELECT`）中；出现在 `WHERE` / `JOIN ON` / `GROUP BY` / `HAVING` 会报 `Window functions are not allowed in WHERE, JOIN ON, GROUP BY, or HAVING`。
  - 嵌套窗口、窗口与 `GROUP BY`/聚合混用会被拒绝。
  - `make_window_col` 对完全相同的窗口规格去重。比较包括函数、参数、分区、排序和帧。显式默认帧会先归一化，避免累积两次。
  - 结果类型：`RowNumber`/`Rank`/`DenseRank`/`Count`/`CountStar` → `TInt`；`Avg` → `TFloat`；`Sum` → 参数类型（无参数时 `TFloat`）。
  - 逻辑计划节点 `LWindow(input~, specs~, out_cols~)` 放在 `LSort` / `LProject` / `LDistinct` / `LLimit` 之下、`LFilter` 之上（`WHERE` 先于窗口执行）。

### 4.2 执行语义

`exec/executor.mbt` 的 `PWindow` 执行器按 `WindowSpec` 逐个计算：

1. **分区**：无 `PARTITION BY` 时整个输入是一个分区；否则按分区键哈希分桶，`NULL` 分区键自成一组（`group_keys_equiv` 用 `exact_key_equiv` 比较，`NULL = NULL` 在分组语境下视为同组）。
2. **排序**：有 `ORDER BY` 时按 `value_order_cmp` 排序，约定 `ASC NULLS LAST` / `DESC NULLS FIRST`；并列时用输入行号做稳定 tie-break。
3. **编号**：
   - `ROW_NUMBER`：分区内 `1..plen` 递增，调用 `@verified.window_row_number_next`；
   - `RANK`：相同排序键的 peer 组共享名次，下一组名次 `rank + peers`（跳号），调用 `@verified.window_rank_advance`；
   - `DENSE_RANK` 每遇到新的同值组，名次加一。
   - 未指定帧时，无排序的聚合覆盖整个分区。有排序时按 `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW` 累积，同值行共享结果。
4. **输出**：把窗口结果列追加到输入行末尾，保持输入行顺序；上层 `LSort`/`LProject`/`LLimit` 继续处理。

`PWindow` 在 `O0`–`O8` 都会 lowering 为 `WindowExec(specs=N)`；`O5`–`O8` 的输入可以是列式计划，窗口本身通过 `exec_plan_rows` 的行路径计算后再转回批次（`exec/latemat.mbt` 的 `PWindow` 分支）。因此窗口函数目前是“列式输入 + 行式窗口计算”，而不是完全融合进 `HolisticProgram`。

### 4.3 两笔与两天

[销售示例](../README.mbt.md#two-rows-or-two-days)的四笔金额为 5、7、3、8，日期为 1、2、2、5。按日期和编号取最近两笔，`ROWS 1 PRECEDING` 的结果为 5、12、10、11。按日期取两天，`RANGE 1 PRECEDING` 的结果为 5、15、15、8。后者在第 2 天同时看到两笔销售，第 5 天只看到当天的销售。

`exec/window_frame.mbt` 对排好序的分区维护左闭右开区间。每一行的聚合参数只计算一次，左右边界只向前移动。数值 `RANGE` 偏移要求单个排序键，文本和 NULL 取当前同值组。对于升序的 `0.1 PRECEDING` 起点，SQLite 比较的是候选键加 0.1 后是否达到当前键。若把偏移移到右边，`0.4 - 0.1` 会略大于 0.3，从而漏掉一行。差分 A198 固定了这个边界。

### 4.4 形式化验证

Round 10 W3-02 新增 4 个窗口定理（`verified/invariants.mbt` 第 41–44 条）：

- `window_partition_len(part_start, part_end, nrows)`：分区长度非负且不越界；
- `window_frame_end(part_start, part_end, cur)`：累积帧右端 `cur + 1` 在 `(part_start, part_end]` 内；
- `window_rank_advance(rank, peers)`：`RANK` 跳号后严格递增且不溢出；
- `window_row_number_next(rn, part_len)`：`ROW_NUMBER` 递增且不超过分区长度。

生产代码通过 `exec/round10_window.mbt` 的 `window_rank_next` 等包装函数调用，并在 `sqlopt_round10_proofconf_test.mbt` 中做运行时交叉验证。

开发源码新增第 45 和 46 条契约。`window_rows_boundary` 在加偏移前截断，避免 `Int32` 溢出。`window_exclusive_end` 将反向边界归一为空区间，确保 `0 <= start <= end <= len`。它们限定索引范围，完整 SQL 语义通过下列测试复核。

```bash
moon test sqlopt_round10_window_frame_test.mbt --deny-warn --target all
moon prove --deny-warn verified
moon build cmd/main --target native --release
python3 -B scripts/window_frame_gate.py --levels O0,O1,O2,O3,O4,O5,O6,O7,O8
```

### 4.5 当前边界与扩展点

显式帧支持 `SUM`、`AVG`、`COUNT` 和 `COUNT(*)`。`ROWS` 偏移仅接受非负整数字面量，`RANGE` 也接受非负小数。仍未支持 `GROUPS`、`EXCLUDE`、`NTILE`、`LAG`、`LEAD`、`FIRST_VALUE`、`LAST_VALUE`、窗口内的 `DISTINCT` 和同层分组混用。可先在 CTE 中聚合，再在外层开窗。

[#37](https://github.com/xinorigin/sqlopt/issues/37) 和 [#38](https://github.com/xinorigin/sqlopt/issues/38) 的本地实现待复核。参与方式见[贡献指南](good-first-issues.md)。

---

## 5. `moon prove`：Why3 + Z3 形式化验证

### 5.1 结构

- `verified/specs.mbtp`：逻辑侧谓词，例如 `sorted_slice`、`lower_bound_post`、`upper_bound_post`、`zonemap_classify_ok`、`null_abs_matches`、`dict_rank_order_ok`、`topk_slice_valid` 等。
- `verified/invariants.mbt`：开发源码中有 46 个可执行定理函数，使用 MoonBit 的 `where { proof_require: ..., proof_ensure: ..., proof_assert ... }` 契约；函数体本身仍是可运行代码，生产代码直接调用它们。
- `moon prove --deny-warn verified` 调用 Why3 + Z3 生成并检查 WhyML 证明义务。

以下输出保留发布版记录。开发工具链默认模式报告 46 个目标全部通过。

```text
$ moon prove --deny-warn verified
XinOrigin/sqlopt/verified
  Succeeded: 92 goals proved

Summary:
  1 of 1 packages proved
  92 goals proved
```

在严格 32 位有符号溢出检查的 `prelude_proof_machine_int` 下：

```text
$ MOON_PROVE_PRELUDE_OVERRIDE=$HOME/.moon/lib/prelude_proof_machine_int \
    moon prove --deny-warn verified
  Failed: 116 goals proved, 9 timeout
```

9 个超时目标集中在非线性算术（`and_selectivity_bp`、`containment_join_card`、`semi_join_card_bound` 等），默认无界整数 `prelude_proof` 下全部证毕、0 超时。

### 5.2 定理分组

| 组 | 定理编号 | 覆盖内容 |
| :--- | :--- | :--- |
| 选择率与基数 | 1–5 | 选择率钳制、`AND`/`OR` 单调性与 De Morgan 界、连接基数上界、`SemiJoin` 不放大 |
| Cascades 剪枝 | 6, 13 | 连接下界剪枝、顺序感知剪枝的全称量化可靠性 |
| SWAR / 位图 | 7, 27 | 64-bit 有效位图字数覆盖、位范围 |
| 二分查找 | 8–9 | `lower_bound` / `upper_bound` 循环不变式与后置条件 |
| ZoneMap / 直寻址 / CSR | 10–12, 25–26 | 6 算子 × 3 态 `IntZoneMap`、`Int32` 全范围偏移、CSR 切片长度、探测/裁剪边界 |
| `NullAbs` | 14–17 | 6 态 `NOT`/`AND`/`OR`/`is_falsy` 与具体 3VL 一致 |
| 主键 / 字典 / Top-K / 哈希链 | 18–24, 28, 37–38 | `DenseIdentityPK` 行号双射、PK 扫描窗口、有序字典阈值、Top-K 切片防溢出、堆接受/容量/子索引、哈希链终止 |
| Round 10 重写 | 29–36 | `IN`-list 查找/哈希探测/3VL、`LIKE` 前缀后继/区间/`NOT LIKE` 3VL、`IS NULL` 位图补集/3VL |
| 集合运算 | 39–40 | `UNION ALL` 长度上界、有序归并剩余计数严格递减（终止性） |
| 窗口函数 | 41–46 | 分区长度、累积帧右端、排名递增、行偏移截断、空帧归一化 |

### 5.3 两个例子

**`NullAbs` 的 `NOT` 转移**（`verified/invariants.mbt`）：

```moonbit
pub fn null_abs_not(
  a : Int32,
) -> Int32 where {
  proof_require: 0 <= a && a <= 5,
  proof_ensure: res => {
    0 <= res &&
    res <= 5 &&
    (∀ t : Int32,
      0 <= t && t <= 2 && null_abs_matches(a, t) →
      null_abs_matches(res, if t == 1 { 0 } else if t == 0 { 1 } else { 2 }))
  },
} {
  if a == 1 {
    2
  } else if a == 2 {
    1
  } else if a == 0 || a == 3 {
    3
  } else {
    5
  }
}
```

`null_abs_matches(a, t)` 把抽象状态映射到具体三值 `0=False, 1=True, 2=Unknown`；`if t == 1 { 0 } else if t == 0 { 1 } else { 2 }` 是 `NOT` 在具体 3VL 上的编码（`0↔2`，`1↔1`，`2→2`）。`a == 4`（`NeverTrue`）与 `a == 5`（`MayVary`）都映射到 `5`（`MayVary`），正是为了覆盖 `NOT(UNKNOWN) = UNKNOWN`。

**`lower_bound_verified` 的循环不变式**：

```moonbit
proof_invariant: lo <= i,
proof_invariant: i <= j,
proof_invariant: j <= hi,
proof_invariant: ∀ k : Int32, lo <= k && k < i → data[k] < bound,
proof_invariant: ∀ k : Int32, j <= k && k < hi → data[k] >= bound,
proof_yield: res => lower_bound_post(data, lo, hi, bound, res),
```

它证明二分查找在任意有序切片上返回第一个 `>= bound` 的位置，供 `ClusteredScanRange` 与 `StrCol` 字典查找使用。

### 5.4 如何新增一个定理

1. 在 `verified/specs.mbtp` 定义逻辑谓词（如 `topk_slice_valid`）。
2. 在 `verified/invariants.mbt` 写可执行函数，加 `proof_require` / `proof_ensure`，必要时加 `proof_assert` 和循环 `proof_invariant`。
3. 在生产代码中调用 `@verified.<fn>`（保留边界外回退路径）。
4. 在 `sqlopt_round10_proofconf_test.mbt` 或对应测试中做运行时交叉验证。
5. 运行 `moon prove --deny-warn verified`，再跑一次 `prelude_proof_machine_int` 观察是否引入新的超时。

---

## 6. `O8_CompiledPipeline`：扁平 `#valtype` 编译管线

### 6.1 `O7` 的 `HolisticProgram`：无数据 IR

`O7_HolisticFusion` 在规划阶段把物理计划编译成 `HolisticProgram`（`plan/holistic_ir.mbt`）：

- `HLeafIR`：表名、列索引、`HPredIR` 谓词、可选 `ClusteredScanRange`；
- `HJoinNodeIR`：连接树（`HJLeaf` / `HJJoin`），记录连接类型、左右键、是否 merge join、叶子集合、可折叠过滤等；
- `HPredIR`：`PIntConst`、`PFloatConst`、`PStrEq`、`PStrNe`、`PStrCmp`、`PIntColCmp`、`PColIsNull`、`PColIsNotNull`、`PAlwaysFalse`、`PFallback`、`PInSet`；
- `HNumIR` / `HAggIR` / `HGroupIR` / `HSortIR` / `HProjIR`：数值表达式、聚合、分组、排序、投影。

关键设计是**数据无关**：IR 里没有 `Table`、`ColTable`、`ColVec`、`dict_id` 或行快照；每次执行时 `bind_leaf_ir` 才把 IR 绑定到当前 `Catalog` 的实时列向量。因此 `ANALYZE` 后插入新行、或同一个 `Database` 多次查询，都不会读到陈旧快照。

执行时 `compile_join_pipeline` 把连接树线性化为 `HLinearStep` 列表（`exec/holistic.mbt`）：

- `LProbePK`：`DenseIdentityPK` / `UniqueDirect` 主键直寻址，$O(1)$ 零构建连接；
- `LProbeCSR` / `LProbeUnclusteredCSR`：`ClusteredCSR` / 按需构建的 `UnclusteredCSR` 外键连接；
- `LHashLookup`：通用哈希查找（`DirMap1` 等）；
- `LSemiAntiCSR` / `LSemiAntiOffsets` / `LSemiAntiUnclusteredCSR` / `LSemiAntiBits`：半连接/反连接；
- 之后进入 `HolisticAggSink`（`GUniqueDirect1`/`GUniqueDirect2`/`GStrDictDirect`/`GHashInt2`、无装箱 `HAVING`、有界 Top-K）。

### 6.2 `O8` 的编译步骤

`O8_CompiledPipeline` 复用 `O7` 的优化结果（`optimize_holistic` + `compile_holistic_program`），只是在 `PVectorTier` 上标记 `tier=8`，执行时走 `execute_holistic_physical_o8` → `try_exec_holistic_prog(..., o8=true)`。

`exec/holistic_o8.mbt` 做两件事：

1. **`CPred`**：把叶子谓词编译成扁平 `#valtype` 结构（`tag`、`data_i`/`data_f`/`valid`、`op`、`rhs_i`/`rhs_f`/`rhs_did`、`is_lt`、左右列数据等），`eval_cpreds` 用整数 tag 分支直接比较，避免逐行遍历 `Array[HBoundPred]` 的装箱枚举。
2. **`CStep`**：把 `HLinearStep` 编译成扁平 `#valtype` 结构，`compile_csteps` 支持 1–7 步，覆盖：
   - `kind=0`：`LProbePK(is_left_join=false)`（`DenseIdentityPK` / `UniqueDirect`）；
   - `kind=1`：`LProbeUnclusteredCSR(is_left_join=false)`；
   - `kind=2`：`LProbeCSR`（含 `col_cmp` 列比较）；
   - `kind=3`：`LSemiAntiCSR`；
   - `kind=4`：`LSemiAntiOffsets`；
   - `kind=5`：`LSemiAntiUnclusteredCSR`；
   - `kind=6`：`LSemiAntiBits`。

`CExecCtx::run` 是递归驱动：按 `kind` 直接读取 `CStep` 字段，用 `@verified.dense_pk_row_index_safe`、`@verified.direct_hash_offset_safe`、`@verified.pk_scan_window_contains` 等已验证边界做索引安全检查；对尾步 CSR 支持 `hoist_csr` 快速路径、直接地址分组、双线性 `FAffineMul` 聚合等。

### 6.3 回退策略（正确性优先）

`O8` 只在满足条件时启用编译管线，否则回退到 `O7` 或 `latemat`：

- 驱动扫描范围 `< 256` 行；
- 含 `is_left_join=true` 的 `LProbePK` / `LProbeUnclusteredCSR` / `LHashLookup`；
- 含 `LSemiAnti*` 步骤；
- `compile_csteps` 返回 `None`（步数 > 7 或不支持的 step）；
- `bind_leaf_ir` 返回 `None`（IR 形状超出推送管线范围）；
- 叶子谓词无法编译为 `CPred`。

因此 `O8` 的 `work` / `logical_work` 与 `O7` 逐查询一致，不会因为“少算工作”而虚假变快。`sqlopt_round10_inlist_test.mbt`、`sqlopt_round10_like_test.mbt`、`sqlopt_round10_isnull_test.mbt`、`sqlopt_round10_setops_test.mbt` 等都有 `O7 === O8` 的 work 相等断言。

### 6.4 实测效果

在安静机器重测（`docs/audits/round_10_o8_bench.md`，`scale=2`，12 条 TPC-H 查询）：

| 指标 | `O7_HolisticFusion` | `O8_CompiledPipeline` | 变化 |
| :--- | ---: | ---: | ---: |
| Total Work | 101 | 101 | 0.0% |
| Logical Work | 4,576 | 4,576 | 0.0% |
| Exec (µs) | 40.7 | 37.7 | **-7.2%** |
| Plan (µs) | 134.8 | 133.5 | -1.0% |

累计 `O0 → O7`：执行延迟快 **7,768.1×**，工作量减少 **96,872.4×**。在 `G01`–`G30` 上，`scripts/genbench_gate.py` 强制 `O7 === O0` 逐位等价，并检查 `O8` 与 `O7` 的 `work` / `logical_work` / `rows` 逐查询一致；`SF=50` 的 `O7` 基线为 `694,353` work / `810,471` logical，`HolisticProgram` 覆盖 `14/30` 条查询。

### 6.5 如何新增一个 O8 步骤

1. 在 `exec/holistic.mbt` 定义新的 `HLinearStep` 变体，并在 `compile_join_pipeline` 中生成。
2. 在 `exec/holistic_o8.mbt` 的 `compile_csteps` 中增加对应 `kind` 与字段填充；在 `CExecCtx::run` 中实现执行分支。
3. 保持 `O7` 解释器路径可用；对不支持的形状返回 `None` 回退。
4. 在 `sqlopt_round10_o8_bench_test.mbt` 或对应特性测试中断言 `O7`/`O8` 的 `work`、`logical_work`、结果完全一致。
5. 运行 `python3 scripts/genbench_gate.py` 与 `python3 scripts/o8_bench.py --require-quiet`。

---

## 7. 差分验证：SQLite 3.45.1、`O0` 与反过拟合门禁

`sqlopt` 不信任单一实现，所有优化都必须通过三层独立验证：

### 7.1 外部预言机：SQLite 3.45.1

`scripts/sqlite_conformance.py` 用 Python 标准库 `sqlite3`（SQLite `3.45.1`，`PRAGMA case_sensitive_like = ON`）作为外部预言机，对 `O0`、`O7`、`O8` 三个级别逐查询比较：

- 12 条倾斜 TPC-H 查询（`Q01`–`Q12`，`scale=2`，2,050 行）；
- 168 条对抗式用例（`A01`–`A168`），覆盖 ANSI 3VL、`NOT IN` 与 `NULL`、`EXISTS`/`NOT EXISTS`、`LEFT JOIN` 的 `ON` vs `WHERE`、`NULL = NULL`、`COALESCE`、`CASE WHEN`、`HAVING`、`ORDER BY` + `LIMIT`/`OFFSET`、字典序字符串、`DISTINCT`、空结果标量/分组聚合、负数除法/取模、Kleene 3VL、`JOIN ... USING`、CTE、集合运算、`LIMIT` 溢出边界，以及 Round 10 的 `RIGHT`/`FULL OUTER JOIN`、`CREATE VIEW`/`INSERT ... SELECT`、窗口函数、`IN`-list 哈希、`LIKE` 前缀、`IS NULL` 探测、Top-K、`NATURAL JOIN`、`WITH` 列别名、`UNION DISTINCT`、`WITH RECURSIVE` 拒绝、负 `OFFSET`、重复列名、CLI JSON 转义。

当前结果：**180/180 PASS**（`CONFORMANCE.md`），最大浮点缩放漂移 `3.63e-16`（容差 `1e-9`），总验证耗时约 `387 ms`。

比较规则：

- `int` / `str` / `None` 精确匹配；
- 浮点：`abs(a - b) <= 1e-9 * max(1.0, abs(a), abs(b))`；
- 无顶层 `ORDER BY` 时按多重集（bag）比较；
- 可空 `ORDER BY` 用 `sqlite_sql` 对齐 PostgreSQL 约定（`ASC NULLS LAST` / `DESC NULLS FIRST`）。

运行：

```bash
moon build cmd/main --target native --release
python3 scripts/sqlite_conformance.py --levels O0,O7,O8 --markdown-report CONFORMANCE.md
```

### 7.2 内部预言机：`O0_Baseline`

每个优化级别都必须与 `O0_Baseline` 逐位等价。测试中大量使用：

```moonbit
let r0 = db.query_with_level(sql, O0_Baseline)
for lv in [O1_Rewrite, O2_Physical, O3_DPhypCBO, O4_Cascades,
           O5_Vectorized, O6_LateMat, O7_HolisticFusion, O8_CompiledPipeline] {
  assert_true(@types.results_equiv(r0, db.query_with_level(sql, lv), ordered=true))
}
```

`bench_suite/diff_fuzzer.mbt` 提供 315 行对抗式 4 表目录（覆盖 `DenseIdentityPK`、`UniqueDirect`、`MultiCSR`、多字 SWAR 位图、ZoneMap、NULL、孤儿外键、重复键、负数、MCV 倾斜），每轮跑 150 个随机种子生成 SQL，比较 `O_k === O0`。

### 7.3 反过拟合门禁：`G01`–`G30`

`bench_suite/gen_workload.mbt` 定义 30 条独立于 TPC-H 12 条查询的广义负载（`G01`–`G30`），覆盖 `DISTINCT`、`LIMIT/OFFSET`、多键 `GROUP BY`、4 表雪花、`LEFT JOIN` 链、相关 `EXISTS`/`NOT EXISTS`、`IN`/`NOT IN` 子查询、字符串过滤、`HAVING`、派生表、逗号连接、`CASE WHEN`、`COUNT(DISTINCT)`、标量聚合、Top-K，以及 Round 10 的 `RIGHT`/`FULL OUTER`/`NATURAL JOIN`、窗口函数、大 `IN` 列表、`LIKE` 前缀、`IS NULL`、Top-K `OFFSET`、CTE 列别名、`UNION DISTINCT`。

`scripts/genbench_gate.py` 检查：

1. `main.exe --genbench-check 2` 输出 `GENBENCH_EQ:PASS`，覆盖 30 条查询，`O7 === O0` 且 `O8` 与 `O7` 的 work/logical 一致；
2. `SF=50` 的确定性 `work` / `logical_work` 相对 `bench_suite/genbench_baseline.json` 不回归（默认总容差 5%，单查询 25%，50 work 绝对下限）；
3. 逐查询 `O8` 与 `O7` 的 `work` / `logical_work` / `rows` 一致；
4. 墙钟时间仅作参考（共享机器上 `--time-tol 0`，不硬门禁）。

```bash
moon build cmd/main --target native --release
python3 scripts/genbench_gate.py
```

### 7.4 四后端与 WasmGC 冒烟

- `moon test --deny-warn --target all`：**248/248 × 4 = 992** 次执行全部通过（`wasm`、`wasm-gc`、`js`、`native`）。
- `docs/audits/round_10_backend_audit.md` 记录 4 后端 CLI 差分（29 条查询 JSON 输出逐字节一致）、WasmGC 重建（`web/sqlopt_engine.wasm`，`582.7 KiB` / gzip `205.0 KiB`）与 Node 22 冒烟（5 个导出、12 个 presets、9 档、19 条 featureQueries、视图/`INSERT ... SELECT`）。
- 已知 CLI 小问题：JS 后端 `@env.args()` 包含 `node` 与脚本路径，直接 `moon run cmd/main --target js -- ...` 时子命令不匹配；已整理为 [Issue #41](https://github.com/XinOrigin/sqlopt/issues/41)。

---

## 8. 本地复现与参与贡献

### 8.1 一键验证

```bash
# 1. 格式、接口与四后端零警告编译
moon fmt --check
moon check --deny-warn --target all

# 2. 全量测试（248 × 4 后端）
moon test --deny-warn --target all

# 3. 形式化验证（默认 92 goals；machine_int 116 proved / 9 timeout）
moon prove --deny-warn verified
MOON_PROVE_PRELUDE_OVERRIDE=$HOME/.moon/lib/prelude_proof_machine_int \
  moon prove --deny-warn verified

# 4. 9 阶 TPC-H 进展与统计基准
moon run cmd/main --target native --release
moon bench --target native --release
moon bench --target wasm-gc --release

# 5. SQLite 3.45.1 差分一致性（180/180）
moon build cmd/main --target native --release
python3 scripts/sqlite_conformance.py --levels O0,O7,O8 --markdown-report CONFORMANCE.md

# 6. G01–G30 反过拟合门禁
python3 scripts/genbench_gate.py

# 7. 安静机器 O7/O8 交错重测
python3 scripts/o8_bench.py --require-quiet

# 8. 浏览器工作台
python3 -m http.server 8080 -d web
```

### 8.2 从哪里开始读代码

1. `sqlopt.mbt`：`Database` 公共 API（`exec_script`、`query_with_level`、`explain`、`analyze_all`）。
2. `sql/lexer.mbt` + `sql/parser.mbt`：SQL 表面。
3. `plan/binder.mbt` + `plan/plans.mbt`：逻辑计划与 `LWindow`/`LSetOp` 等节点。
4. `optimizer/rewrite.mbt`：`NullAbs`、子查询解嵌套、下推、`LIKE` 前缀、位掩码快速路径。
5. `optimizer/dphyp.mbt` + `optimizer/cascades.mbt`：连接枚举与属性驱动 Memo。
6. `optimizer/vectorized.mbt`：`O5`–`O7` 扁平 Arena 与 `HolisticProgram` 编译。
7. `exec/holistic.mbt` + `exec/holistic_o8.mbt`：融合推送与 O8 编译管线。
8. `verified/invariants.mbt` + `verified/specs.mbtp`：形式化契约。
9. `scripts/sqlite_conformance.py` + `scripts/genbench_gate.py`：差分与门禁。

### 8.3 社区任务与技能草稿

- [`docs/good-first-issues.md`](good-first-issues.md)：功能验证清单，包括 `DENSE_RANK`（[#37](https://github.com/XinOrigin/sqlopt/issues/37)）、显式窗口帧（[#38](https://github.com/XinOrigin/sqlopt/issues/38)）、更多 SQLite 差分用例（[#39](https://github.com/XinOrigin/sqlopt/issues/39)）、可运行文档示例（[#40](https://github.com/XinOrigin/sqlopt/issues/40)）、JS CLI argv 归一化（[#41](https://github.com/XinOrigin/sqlopt/issues/41)），以及已有的 CLI REPL/CSV（[#4](https://github.com/XinOrigin/sqlopt/issues/4)）。
- [`docs/skills-pr-draft.md`](skills-pr-draft.md)：面向 `moonbitlang/skills` 的 `sqlopt` agent skill 草稿（`skills/sqlopt/SKILL.md`、PR 标题/正文、验证命令）。
- 社区技能跟踪：[Issue #8](https://github.com/XinOrigin/sqlopt/issues/8)。

> 本文档与 `docs/good-first-issues.md`、`docs/skills-pr-draft.md` 由 Round 10 W4-04 维护；版本号、测试数、prove 计数与 conformance 计数在每次发布前应与实际命令输出同步。
