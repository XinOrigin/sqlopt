# `sqlopt` — 纯 MoonBit 基于代价的 SQL 查询优化器与全阶段融合推送引擎

[![CI](https://github.com/XinOrigin/sqlopt/actions/workflows/ci.yml/badge.svg)](https://github.com/XinOrigin/sqlopt/actions/workflows/ci.yml)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Targets: wasm-gc | wasm | js | native](https://img.shields.io/badge/MoonBit_1.0-wasm--gc_%7C_wasm_%7C_js_%7C_native-10b981)](moon.mod)
[![Formal Verification: moon prove 92/92 Z3](https://img.shields.io/badge/moon_prove-92%2F92_Proved_(Why3_%2B_Z3)-6366f1)](verified/invariants.mbt)
[![SQLite 3.45.1 Conformance: 180/180](https://img.shields.io/badge/SQLite_3.45.1_Oracle-180%2F180_PASS-0ea5e9)](CONFORMANCE.md)
[![Tests: 248](https://img.shields.io/badge/tests-248%2F248_PASS-22c55e)](sqlopt_test.mbt)
[![WasmGC (source): 603,522 B raw / 214,995 B gzip](https://img.shields.io/badge/WasmGC_(source)-603%2C522_B_raw_%2F_214%2C995_B_gzip-8b5cf6)](web/sqlopt_engine.wasm)
[![mooncakes.io](https://img.shields.io/badge/mooncakes.io-XinOrigin%2Fsqlopt-f59e0b.svg)](https://mooncakes.io/docs/XinOrigin/sqlopt)
[![Live Demo](https://img.shields.io/badge/Live_Demo-GitHub_Pages-22c55e.svg)](https://xinorigin.github.io/sqlopt/)

[English](README.mbt.md) | 简体中文

`sqlopt`（GitHub 发布版本 **`v1.5.0`**，mooncakes.io 注册表版本 **`0.15.0`**，两者内容一致）是一个**零外部依赖、纯 MoonBit** 的分析型 SQL 查询优化器与列式向量化执行引擎，面向浏览器内嵌 OLAP（`wasm-gc` 仅 **`596,650 B`** / gzip 后 **`209,928 B`**，通过 WasmGC `js-string` 内置直接加载，零 JS 胶水）、边缘分析与数据库编译器研究。

它完整实现了 **9 阶优化体系（`O0_Baseline` → `O8_CompiledPipeline`）**，组合了 **6 态 `NullAbs` 代数重写**、**关联子查询解嵌套**、**无排序列式 `ANALYZE`（Top-K MCV + 16 桶等深直方图）**、**Moerkotte-Neumann `DPhyp` 超图稠密连接枚举**、**Columbia/Cascades 自顶向下属性驱动 `Memo` 搜索**、**64-bit SWAR 有效位图列式执行**、**64 行 ZoneMap + $O(1)$ `ClusteredCSR` / `ColIndex`（`DenseIdentityPK`、`UniqueDirect`、`MultiCSR`）/ 惰性 `UnclusteredCSR` + 有序 `StrCol` 字典**、**无数据快照 `HolisticProgram` 全阶段融合推送**、**Round 10 SQL 表面**（`RIGHT`/`FULL OUTER`/`NATURAL` JOIN、`CREATE VIEW`、`INSERT ... SELECT`、窗口函数、`WITH` 列别名、`UNION DISTINCT`、`WITH RECURSIVE`）、**Round 10 优化器规则**（IN-list 哈希集合、`LIKE 'prefix%'` 范围重写、`IS NULL` 有效位图探测、有界 Top-K 堆）、**`moon prove`（`Why3` + `Z3`）形式化验证不变量（`44` 个生产直连定理，`92/92` 项验证目标，默认无限精度整数下 0 超时；`prelude_proof_machine_int` 下 116/125 通过，9 项非线性算术目标超时）**，以及 **独立的 `SQLite 3.45.1` 差分一致性验证（`180/180` 通过）**。

> **版本说明**：MoonBit 1.0 正式版之前，mooncakes.io 只接受主版本为 `0` 的包，因此注册表以 **`XinOrigin/sqlopt@0.15.0`** 发布，内容与 GitHub 发布 **`v1.5.0`** 完全一致。`moon add XinOrigin/sqlopt` 会安装 `0.15.0`。

## `v1.5.0`（Round 10）更新要点

- **SQL 表面**：`RIGHT [OUTER] JOIN`、`FULL [OUTER] JOIN`、`NATURAL [INNER | LEFT | RIGHT | FULL] JOIN` 与 `USING` 收口；`CREATE VIEW name [(col, ...)] AS SELECT ...`（嵌套视图、实时重求值、列名表校验）；`INSERT INTO table [(col, ...)] SELECT ...`（列名表、NULL 默认值、自插入快照、聚合源、0 行无操作、约束失败原子性）；窗口函数 `ROW_NUMBER()`、`RANK()`、`SUM`/`AVG`/`COUNT`/`COUNT(*) OVER (PARTITION BY ... ORDER BY ...)`（默认 `RANGE` peers 帧）；`WITH name(c1, ...) AS (...)` 列别名；`UNION DISTINCT`；`WITH RECURSIVE`（线性 `UNION`/`UNION ALL`、去重终止、多列状态、1,000 次迭代 / 100,000 行上限）。
- **优化器与执行规则**：IN-list 哈希集合（整数列表 ≥ 8 项使用开放寻址哈希；字符串列表使用有序 `StrCol` 字典位图；保持 ANSI 3VL/NULL/NaN 语义）；`LIKE 'prefix%'` 范围重写（`TStr` 纯字面前缀改写为 `col >= 'prefix' AND col < succ(prefix)`）；`IS NULL` / `IS NOT NULL` 有效位图探测 + 64 行 ZoneMap/摘要裁剪；`ORDER BY ... LIMIT` 有界 Top-K 堆（容量 `min(ng, offset + limit)` 防溢出，稳定并列排序）。
- **验证**：新增 17 个 `moon prove` 定理（共 44 个，**92/92** 项验证目标，0 超时；`prelude_proof_machine_int` 下 116/125 通过，9 项非线性目标超时）；新增 72 条 SQLite 差分一致性用例（`A97–A168`，共 **180/180**：12 条 TPC-H + 168 条对抗式，O0/O7/O8）；新增 10 条 genbench 查询（`G21–G30`，共 **30** 条，SF=50 下 O7 work `694,353` / logical `810,471`，14/30 命中 HolisticProgram，O8 逐查询一致门禁）；**248** 项测试 × 4 后端 = **992** 次执行。
- **修复**：负 `OFFSET`/`LIMIT` 归零；`SELECT *` 连接保留重复列名；CLI JSON 转义对齐 RFC 8259；`UNION ALL` 线性预分配/合并；集合运算 `EXPLAIN ANALYZE` 单次执行；复合 `ORDER BY` + `SELECT *` + `GROUP BY` 绑定/排序修复。
- **WasmGC 工作台**：**596,650 B** raw（`582.7 KiB`）/ **209,928 B** gzip（`205.0 KiB`），5 个导出，12 条 TPC-H 预设 + 10 条 Round 10 特性预设，9 档（`O0` → `O8`），Node 22 冒烟通过。

---

> 上方数据对应已发布版本。当前源码新增 `DENSE_RANK`、聚合窗口显式帧和 [32 条差分用例](CONFORMANCE.md)。在仓库根目录运行 `moon test README.mbt.md --deny-warn --target all` 可验证[全部示例](README.mbt.md#sql-examples-you-can-run)。本地工作台会标明各档的执行与对比状态。已发布的包和 Pages 演示仍使用旧版代码。

## 安装

```bash
moon add XinOrigin/sqlopt
```

在你的 `moon.pkg` 中导入 `"XinOrigin/sqlopt"`（按需再导入 `"XinOrigin/sqlopt/plan"` 或 `"XinOrigin/sqlopt/types"`）：

```moonbit
import {
  "XinOrigin/sqlopt",
  "XinOrigin/sqlopt/types",
}
```

想先不写代码直接体验？打开在线工作台 **https://xinorigin.github.io/sqlopt/**，或阅读 [`docs/quickstart-zh.md`](docs/quickstart-zh.md) 的逐步教程。

---

## Quickstart 示例

[`examples/quickstart`](examples/quickstart) 是一个可直接运行的内存数据库示例，会创建客户与订单表、执行 `ANALYZE`，并对比 `O0_Baseline` 与 `O7_HolisticFusion` 计划。在仓库根目录运行：

```bash
moon run examples/quickstart --target js
moon run examples/quickstart --target native --release
```

## 快速开始（Quickstart）

下面的 `moonbit` 代码块仅供阅读，`moon test` 不会将它作为 doctest 执行。对应的测试位于 [`README.mbt.md`](README.mbt.md) 的 `mbt check` 代码块中，可用 `moon test --target all` 在四个后端上运行。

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
assert_eq(r7.rows.length(), 2)
assert_true(@types.results_equiv(r0, r7, ordered=true))
let plan_text = db.explain(sql, level=O7_HolisticFusion)
// 6 态 NullAbs 因 `WHERE e.salary > 100.0` 拒绝 NULL 而将 LEFT JOIN 提升为 INNER JOIN
assert_true(plan_text.contains("INNER JOIN"))
assert_true(plan_text.contains("HolisticPushPipeline"))
```

查询结果：

```text
name | staff | total_comp
----+-----+----
Optimizer | 2 | 430
Storage | 1 | 190
```

Round 10 新特性示例（视图、`INSERT ... SELECT`、窗口函数、`RIGHT JOIN`、`WITH RECURSIVE`、`NATURAL JOIN`、`UNION DISTINCT`）：

```moonbit
let db = @sqlopt.Database::new(level=O8_CompiledPipeline)
let _ = db.exec_script(
  "CREATE TABLE depts (id INT NOT NULL, name TEXT NOT NULL);" +
  "CREATE TABLE staff (id INT NOT NULL, dept_id INT, salary FLOAT);" +
  "INSERT INTO depts VALUES (1, 'Optimizer'), (2, 'Storage'), (3, 'Unstaffed');" +
  "INSERT INTO staff VALUES (10, 1, 210.0), (11, 1, 190.0), (12, 2, 175.0);" +
  "CREATE VIEW staff_view (dept_id, salary) AS SELECT dept_id, salary FROM staff;" +
  "CREATE TABLE staff_copy (id INT NOT NULL, dept_id INT, salary FLOAT);" +
  "INSERT INTO staff_copy (id, dept_id, salary) SELECT id + 100, dept_id, salary FROM staff;" +
  "ANALYZE;",
)
let sql =
  #|SELECT d.name, s.salary,
  #|       ROW_NUMBER() OVER (PARTITION BY d.name ORDER BY s.salary DESC) AS rn,
  #|       RANK() OVER (PARTITION BY d.name ORDER BY s.salary DESC) AS rk,
  #|       SUM(s.salary) OVER (PARTITION BY d.name ORDER BY s.salary DESC) AS running
  #|FROM depts d RIGHT JOIN staff s ON d.id = s.dept_id
  #|ORDER BY d.name ASC, s.salary DESC
let r0 = db.query_with_level(sql, O0_Baseline)
let r8 = db.query_with_level(sql, O8_CompiledPipeline)
assert_true(@types.results_equiv(r0, r8, ordered=true))
let view_rows = db.query("SELECT COUNT(*) AS n FROM staff_view")
assert_eq(view_rows.rows[0][0].format(), "3")
let rec = db.query(
  "WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM seq WHERE n < 5) SELECT SUM(n) AS total FROM seq",
)
assert_eq(rec.rows[0][0].format(), "15")
let nat = db.query(
  "WITH a(k, v) AS (SELECT id, name FROM depts), b(k, w) AS (SELECT id, name FROM depts) SELECT COUNT(*) AS n FROM a NATURAL JOIN b",
)
assert_eq(nat.rows[0][0].format(), "3")
let un = db.query(
  "SELECT dept_id FROM staff UNION DISTINCT SELECT dept_id FROM staff_copy ORDER BY dept_id",
)
assert_eq(un.rows.length(), 2)
```

`db.explain(sql, level=O7_HolisticFusion, analyze=true)` 会输出逻辑计划、物理计划与执行统计（`output_rows`、`rows_scanned`、`join_cmps`、`hash_probes`、`subq_evals`、`total_work`、`logical_work`）。更多步骤（建表 → `ANALYZE` → 查询 → 对比 `O0`/`O8` → `EXPLAIN ANALYZE` → Round 10 新特性 → 浏览器工作台）见 [`docs/quickstart-zh.md`](docs/quickstart-zh.md)。

---

## 实测 9 阶优化进展（`O0_Baseline` → `O8_CompiledPipeline`）

在 12 条倾斜 TPC-H 分析查询套件上实测（`scale=1`：`1,040` 行，`moon bench` 10 批 `mean ± σ`；`scale=2`：`2,050` 行，用于 `Work` 与 `Logical Work`；相对 `O0_Baseline` 的逐位等价性已在 `248/248` 项测试 × `4` 个后端 = `992/992` 次执行、`180/180` 条外部 `SQLite 3.45.1` 预言机查询以及 `G01–G30` genbench 门禁上验证）：

| 轮次 | 优化级别 | 新增核心优化 | `native`（`moon bench`） | 轮次降幅（`native`） | `wasm-gc`（`moon bench`） | 轮次降幅（`wasm-gc`） |
| :---: | :--- | :--- | ---: | :---: | ---: | :---: |
| **0** | `O0_Baseline` | 词法 `NestedLoopJoin` 参考实现（oracle） | `84.26 ms ± 494.40 µs` | 基线 | `88.73 ms ± 4.13 ms` | 基线 |
| **1** | `O1_Rewrite` | 6 态 `NullAbs` `LEFT->INNER`、`EXISTS`/`IN`/`NOT EXISTS` 解嵌套、下推与列裁剪 | `17.71 ms ± 268.63 µs` | **-79.0%（4.76×）** | `15.77 ms ± 694.90 µs` | **-82.2%（5.63×）** |
| **2** | `O2_Physical` | 规范化 `Int`/`Float` 键哈希、小表构建 `PHashJoin`、流式 `Semi`/`Anti` | `1.10 ms ± 49.14 µs` | **-93.8%（16.10×）** | `811.65 µs ± 26.43 µs` | **-94.9%（19.43×）** |
| **3** | `O3_DPhypCBO` | MCV + 16 桶直方图、`DPhyp` 超图稠密连接、Bloom64 运行时过滤 | `486.70 µs ± 2.71 µs` | **-55.8%（2.26×）** | `402.99 µs ± 18.16 µs` | **-50.3%（2.01×）** |
| **4** | `O4_Cascades` | 自顶向下 `Memo`、`OrderSpec`（`RangeScan` → `PMergeJoin` → Top-K `StreamAgg`）、B&B 剪枝 | `294.56 µs ± 6.90 µs` | **-39.5%（1.65×）** | `248.29 µs ± 5.59 µs` | **-38.4%（1.62×）** |
| **5** | `O5_Vectorized` | `#valtype` Arena + 进位涟漪 `DPhyp` + 64-bit SWAR | `78.29 µs ± 3.94 µs` | **-73.4%（3.76×）** | `53.53 µs ± 215.55 ns` | **-78.4%（4.64×）** |
| **6** | `O6_LateMat` | `SelBatch` 延迟物化、64 行 ZoneMap、`ClusteredCSR`、`FAffineMul`、死槽裁剪 | `53.91 µs ± 1.49 µs` | **-31.1%（1.45×）** | `39.42 µs ± 890.37 ns` | **-26.4%（1.36×）** |
| **7** | `O7_HolisticFusion` | 无数据 `HolisticProgram` IR、`ColIndex` `LProbePK`、惰性 `UnclusteredCSR`、有序 `StrCol` `PStrCmp`、位掩码重写 | **`28.93 µs ± 796.32 ns`** | **-46.3%（1.86×）** | **`22.81 µs ± 199.25 ns`** | **-42.1%（1.73×）** |
| **8** | `O8_CompiledPipeline` | 扁平编译 `CPred`/`CStep` 管线，`bind_cpred` 回退 O7；确定性 work 与 O7 一致 | `28.98 µs ± 70.04 ns` | **+0.2%（1.00×）** | `22.75 µs ± 97.40 ns` | **-0.3%（1.00×）** |
| **总计** | **`O0` → `O7`** | **累计实测加速** | **`84.26 ms` → `28.93 µs`** | **快 `2,912.5×`** | **`88.73 ms` → `22.81 µs`** | **快 `3,890.0×`** |
| **总计** | **`O0` → `O8`** | **编译管线等价（`O8 === O7` work/logical）** | **`84.26 ms` → `28.98 µs`** | **快 `2,907.5×`** | **`88.73 ms` → `22.75 µs`** | **快 `3,900.2×`** |

在 `scale=2`（`2,050` 基础行，`moon run cmd/main --target native --release`）下，12 条查询的执行延迟从 **`315,839.4 µs`（`O0`）降至 `40.7 µs`（`O7`，快 `7,768.1×`）与 `37.7 µs`（`O8`）**；算子工作量降至 **`101`**（较 `O0` 减少 `96,872.4×`）；统一元组级 `Logical Work` 降至 **`4,576`**（减少 `1,022.0×`）；规划器延迟下降 **`-70.6%`**（`O4` `464.72 µs` → `O7` `136.86 µs`；`O8` `142.29 µs`；`wasm-gc`：`O4` `353.11 µs` → `O7` `100.17 µs`，`-71.6%`）。在更大规模因子下（`SF=20` / `SF=50`），`O7` 相对 `O6` 分别快 **`-57.8%` / `-57.2%`**（`native`）与 **`-43.1%` / `-41.0%`**（`wasm-gc`），`O8` 相对 `O7` 分别快 **`-21.1%` / `-14.0%`**（`native`）与 **`-14.6%` / `-10.1%`**（`wasm-gc`）；`scale=1` 端到端 `parse + bind + plan + exec` 下降 **`-31.5%`**（`native`，`450.91 µs` → `308.84 µs`）与 **`-28.0%`**（`wasm-gc`，`384.44 µs` → `276.82 µs`）。在 30 条泛化查询套件（`G01–G30`，`SF=50`）上，`O7` work 为 **`694,353`** / logical **`810,471`**（`14/30` 命中 HolisticProgram；`SF=2` 下相对 `O0` 减少 `-99.42%` work / `-98.30%` logical），`O8` 在每条查询上与 `O7` 的 work/logical/rows 完全一致。完整数据见 [`BENCHMARK.md`](BENCHMARK.md)、[`docs/genbench_baseline.md`](docs/genbench_baseline.md)、[`CONFORMANCE.md`](CONFORMANCE.md) 与 [`docs/audits/`](docs/audits/)。

---

## 架构总览

| 包 | 职责 |
| :--- | :--- |
| [`types/`](types/) | ANSI 三值逻辑 `Value`、`Catalog`（表 + 视图）、`ColTable` / `ColVec`（64-bit SWAR 位图、字典序有序 `StrCol`、64 行 ZoneMap/Bloom 摘要、`ColIndex` [`DenseIdentityPK` / `UniqueDirect` / `MultiCSR`]、$O(1)$ `ClusteredCSR`、自适应按需 `UnclusteredCSR`，以及双口径 `ExecStats` [`total_work()` 与 `logical_work()`]）。 |
| [`sql/`](sql/) | 零依赖流式 LL(1) SQL 词法分析器、Pratt 表达式解析器（`CASE WHEN`、`COALESCE`、`BETWEEN`、`IN`、`EXISTS`、窗口 `OVER`），以及 `SELECT`/`CREATE TABLE`/`CREATE VIEW`/`INSERT VALUES`/`INSERT ... SELECT`/`ANALYZE`/`EXPLAIN` 解析器（含 `RIGHT`/`FULL`/`NATURAL` JOIN、`WITH` 列别名、`UNION DISTINCT`、`WITH RECURSIVE`）。 |
| [`plan/`](plan/) | `#valtype` `ColId` 与 64-bit `RelSet`、名称绑定器（视图展开、窗口位置校验、NATURAL/USING 合并）、`LogicalPlan`（含 `LWindow`）、`PhysicalPlan`、无数据 `HolisticProgram` IR（`holistic_ir.mbt`，含 `PStrCmp`/`PInSet`）与 `EXPLAIN` 格式化器。 |
| [`stats/`](stats/) | 无排序列式 `ANALYZE`（`ndv`、`is_sorted_asc`、Top-K `mcv`、16 桶等深 `histogram`）、区间融合范围选择率，以及 Z3 有界连接基数估计（`containment_join_card`、`semi_join_card_bound`）。 |
| [`optimizer/`](optimizer/) | 九阶渐进优化器（`O0_Baseline` → `O8_CompiledPipeline`）：6 态 `NullAbs` 与 `UInt64` 位掩码重写（`rewrite.mbt`）、Round 10 `LIKE 'prefix%'` 范围重写（`round10_like.mbt`）、`DPhyp` 超图稠密连接（`dphyp.mbt`）、Columbia/Cascades `Memo`（`cascades.mbt`）、`#valtype` 扁平数组 Arena 与全阶段优化（`vectorized.mbt`）。 |
| [`exec/`](exec/) | 参考行执行器（`executor.mbt`）、64-bit SWAR 列式引擎（`columnar.mbt`）、延迟物化 `ClusteredCSR` + `FAffineMul` 引擎（`latemat.mbt`），以及带 `LProbePK`、`LProbeUnclusteredCSR`、`BPStrCmp` 与无装箱 `HAVING`/Top-K 的融合推送管线（`holistic.mbt`）；另含 Round 10 IN-list 哈希集合（`round10_inlist.mbt`）、`IS NULL` 位图探测（`round10_isnull.mbt`）、有界 Top-K 堆（`round10_topk.mbt`）、窗口辅助（`round10_window.mbt`）、集合运算线性合并（`round10_setop.mbt`）与 O8 扁平编译管线（`holistic_o8.mbt`）。 |
| [`verified/`](verified/) | 44 个生产直连定理，覆盖优化器、6 态 `NullAbs`、6 算子 `IntZoneMap`、循环不变式二分查找、`DenseIdentityPK`、`ClusteredCSR`、有序字典、Top-K、IN-list、`LIKE` 前缀、`IS NULL`、集合运算与窗口辅助（`invariants.mbt` + `specs.mbtp`，经 `moon prove --deny-warn verified` 证毕 **`92/92`** 项验证目标，`prelude_proof_machine_int` 下 116/125 通过，9 项非线性算术目标超时）。 |
| [`bench_suite/`](bench_suite/) | 确定性倾斜 7 表 TPC-H 负载（`Q01`–`Q12`，`30 + 1,010 * s` 行）、30 条泛化抗过拟合查询（`G01`–`G30`）与 315 行对抗式 SQL 生成器（`diff_fuzzer.mbt`），用于 QuickCheck 差分模糊测试。 |
| [`internal/query/`](internal/query/) | 库、CLI 和工作台共用的 SELECT 准备、执行、计划展示和跨档结果对比。 |
| [`internal/result_json/`](internal/result_json/) | CLI 和工作台共享的 JSON 编码器，统一列名、结果值和错误的输出。 |
| [`web_api/`](web_api/) & [`web/`](web/) | `#export_name` WasmGC `js-string` 外部库桥接（**`603,522 B`** `.wasm` / **`214,995 B`** gz，零 JS 胶水，5 个导出）+ 自包含浏览器 SQL 计划浏览器（`web/index.html`，12 条 TPC-H + 10 条 Round 10 特性预设，9 档 `O0` → `O8`）。 |

---

## 验证命令

```bash
# 1. 检查格式、接口与四后端零警告编译
moon fmt --check
moon info && git diff --exit-code -- '*.mbti'
moon check --deny-warn --target all

# 2. 运行全部单元测试、卡特兰数最优性证明、README doctest 与 315 行 QuickCheck 模糊查询
moon test --deny-warn --target all

# 3. 运行形式化验证（需安装 Z3）
moon prove --deny-warn verified

# 4. 运行完整 9 阶 TPC-H 进展 CLI 与统计基准（SF=1、SF=20、SF=50、E2E）
moon run cmd/main --target native --release
moon bench --target native --release
moon bench --target wasm-gc --release

# 5. 用 SQLite 对照 CLI 查询结果
moon build cmd/main --target native --release
python3 scripts/sqlite_conformance.py --levels O0,O7,O8
python3 -B scripts/window_frame_gate.py
node scripts/query_gate.mjs  # Node 22+, native CLI + web/sqlopt_engine.wasm

# 6. 运行泛化抗过拟合门禁（G01–G30，O7 === O0，O8 === O7 work/logical/rows）
python3 scripts/genbench_gate.py

# 7. 本地启动零胶水 WasmGC 浏览器工作台（web/index.html）
python3 -m http.server 8080 -d web
```

> `moon prove` 需要本机安装 Why3 与 Z3（CI 在 Ubuntu 上通过 `apt-get install -y z3` 安装）。其余命令在 macOS / Linux / Windows 上均可直接运行。

---

## 在线 Demo 与浏览器工作台

- **在线 Demo**：**https://xinorigin.github.io/sqlopt/**（由 GitHub Pages 部署 `web/`）
- **本地启动**：`python3 -m http.server 8080 -d web`，然后打开 `http://localhost:8080/`

工作台直接加载 `web/sqlopt_engine.wasm`（`603,522 B` / `214,995 B` gzip，`589.4 KiB` / `210.0 KiB`），无需任何 JS 胶水或 CDN。页面提供 12 条 TPC-H 预设查询（`SF=1/2/3/5`）+ 10 条 Round 10 特性预设（`RIGHT`/`FULL OUTER`/`NATURAL` JOIN、窗口函数、IN-list、`LIKE` 前缀、`IS NULL`、Top-K、CTE 列别名、`UNION DISTINCT`）、可编辑 SQL 编辑器（`Ctrl/⌘+Enter` 运行）、`O0` → `O8` 9 档计划卡片、`Physical Plan` / `Logical Plan` / 参考档与 `O8` 的计划差异视图、`Batch Ops` 与 `Logical Work` 遥测、`ANALYZE` 目录统计（NDV、聚簇键、Top-K MCV、16 桶直方图），以及可执行 `CREATE TABLE` / `CREATE VIEW` / `INSERT` / `INSERT ... SELECT` / `ANALYZE` 的自定义 DDL 草稿区。详细操作步骤见 [`docs/quickstart-zh.md`](docs/quickstart-zh.md#8-浏览器工作台使用说明)。

---

## 已知限制

`sqlopt` 面向分析型 SQL（TPC-H 风格），不是 SQLite 的即插即用替代品：

- **SQL 表面**：不支持 `SELECT`/`WHERE` 中的标量子查询；显式帧限于 `SUM`、`AVG` 和 `COUNT` 聚合窗口，偏移量须为非负字面量。暂不支持 `GROUPS`、`EXCLUDE`、`LAG`、`LEAD` 和 `NTILE`；`LIKE` 无 `ESCAPE` 子句。
- **递归 CTE**：`WITH RECURSIVE` 仅在顶层 `SELECT` 支持（派生表/子查询内不支持）；递归项必须使用 `UNION` / `UNION ALL`。
- **视图**：视图体不能包含集合运算（`UNION`/`INTERSECT`/`EXCEPT`）；嵌套视图展开上限为 64 层 / 2000 次。
- **持久化与并发**：纯内存——无事务、WAL 或并发写；DDL/DML 为单进程。
- **优化器权衡**：`LIKE 'prefix%'` 重写会把 1 个谓词变成 2 个范围比较；在非聚簇列上可能提高 `predicate_evals`（例如 genbench `G07` 相对 v1.4.0 +26%），但结果完全一致。genbench 基线按版本刷新。
- **WasmGC 体积**：约 602 KB raw / 214 KB gzip（随新 SQL 特性增长）。

## 文档索引

- [`docs/quickstart-zh.md`](docs/quickstart-zh.md) — 中文逐步教程：从 `CREATE TABLE` 到 `EXPLAIN ANALYZE`、Round 10 新特性，以及浏览器工作台使用说明。
- [`README.mbt.md`](README.mbt.md) — 英文主 README（含可运行的 `mbt check` Quickstart）。
- [`BENCHMARK.md`](BENCHMARK.md) — 完整 `O0..O8` `native` & `wasm-gc` `moon bench` 进展、`SF=20`/`SF=50` 扩展性、E2E 延迟、三阶段规划器吞吐与逐查询 `scale=2` 数据表。
- [`CONFORMANCE.md`](CONFORMANCE.md) — `SQLite 3.45.1` 自动差分一致性报告（12 条 TPC-H + 200 条对抗式 3VL/NULL/外连接/窗口/集合运算查询，`212/212` PASS，O0/O7/O8）。
- [`docs/genbench_baseline.md`](docs/genbench_baseline.md) — 泛化抗过拟合负载 `G01–G30`（30 条查询、SF=50 基线、O8 一致性门禁）。
- [`DESIGN.md`](DESIGN.md) — 深入解析 6 态 `NullAbs`、`DPhyp`、Cascades `Memo`、SWAR、`ColIndex`/`ClusteredCSR`/`UnclusteredCSR`、`HolisticProgram` 推送融合、Round 10 SQL/优化器规则、`92/92` Z3 验证目标与 `Audit-0`..`Audit-10`。
- [`SKILL.md`](SKILL.md) — MoonBit AI Agent 集成指南。
- [`ROADMAP.md`](ROADMAP.md) — `v1.5.0` 基线与 `v1.6.0` 开发路线图。
- [`PROPOSAL.md`](PROPOSAL.md) — 2026-12 MoonBit 开源黑客松参赛申报与验收核对单。
- [`CHANGELOG.md`](CHANGELOG.md) — 版本变更记录（`0.15.0` / `v1.5.0`）。
- [`docs/audits/`](docs/audits/) — 各轮优化、跨后端与基准审计报告。
- [`LICENSE`](LICENSE) — Apache-2.0。
- [`NOTICE`](NOTICE) — 第三方声明。
- [`AI_USAGE.md`](AI_USAGE.md) — AI 使用与贡献披露。
- [`PROJECT_PROPOSAL.md`](PROJECT_PROPOSAL.md) — 项目提案与验收标准。

---

## 路线图与贡献

[贡献指南](docs/good-first-issues.md)列出了验证入口和[工具链说明](docs/audits/moonbit-native-ice.md)。计划中的工作见 [`ROADMAP.md`](ROADMAP.md) 与 [open issues](https://github.com/XinOrigin/sqlopt/issues)。欢迎贡献——提交 PR 前请先运行：

```bash
moon fmt --check
moon info && git diff --exit-code -- '*.mbti'
moon check --deny-warn --target all
moon test --deny-warn --target all
moon prove --deny-warn verified
moon build cmd/main --target native --release && python3 scripts/sqlite_conformance.py --levels O0,O7,O8
python3 -B scripts/window_frame_gate.py
node scripts/query_gate.mjs  # Node 22+, native CLI + web/sqlopt_engine.wasm
python3 scripts/genbench_gate.py
```
