# `sqlopt` — 纯 MoonBit 基于代价的 SQL 查询优化器与全阶段融合推送引擎

[![CI](https://github.com/XinOrigin/sqlopt/actions/workflows/ci.yml/badge.svg)](https://github.com/XinOrigin/sqlopt/actions/workflows/ci.yml)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Targets: wasm-gc | wasm | js | native](https://img.shields.io/badge/MoonBit_1.0-wasm--gc_%7C_wasm_%7C_js_%7C_native-10b981)](moon.mod)
[![Formal Verification: moon prove 75/75 Z3](https://img.shields.io/badge/moon_prove-75%2F75_Proved_(Why3_%2B_Z3)-6366f1)](verified/invariants.mbt)
[![SQLite 3.45.1 Conformance: 108/108](https://img.shields.io/badge/SQLite_3.45.1_Oracle-108%2F108_PASS-0ea5e9)](CONFORMANCE.md)
[![mooncakes.io](https://img.shields.io/badge/mooncakes.io-XinOrigin%2Fsqlopt-f59e0b.svg)](https://mooncakes.io/docs/XinOrigin/sqlopt)
[![Live Demo](https://img.shields.io/badge/Live_Demo-GitHub_Pages-22c55e.svg)](https://xinorigin.github.io/sqlopt/)

[English](README.mbt.md) | 简体中文

`sqlopt`（GitHub 发布版本 **`v1.3.0`**，mooncakes.io 注册表版本 **`0.13.0`**，两者内容一致）是一个**零外部依赖、纯 MoonBit** 的分析型 SQL 查询优化器与列式向量化执行引擎，面向浏览器内嵌 OLAP（`wasm-gc` 仅 **`515 KB`** / gzip 后 **`183 KB`**，通过 WasmGC `js-string` 内置直接加载，零 JS 胶水）、边缘分析与数据库编译器研究。

它完整实现了 **8 阶优化体系（`O0_Baseline` → `O7_HolisticFusion`）与第 9 阶 `O8_CompiledPipeline` 扁平编译管线**，组合了 **6 态 `NullAbs` 代数重写**、**关联子查询解嵌套**、**无排序列式 `ANALYZE`（Top-K MCV + 16 桶等深直方图）**、**Moerkotte-Neumann `DPhyp` 超图稠密连接枚举**、**Columbia/Cascades 自顶向下属性驱动 `Memo` 搜索**、**64-bit SWAR 有效位图列式执行**、**64 行 ZoneMap + $O(1)$ `ClusteredCSR` / `ColIndex`（`DenseIdentityPK`、`UniqueDirect`、`MultiCSR`）/ 惰性 `UnclusteredCSR` + 有序 `StrCol` 字典**、**无数据快照 `HolisticProgram` 全阶段融合推送**、**`moon prove`（`Why3` + `Z3`）形式化验证不变量（`27` 个生产直连定理，`75/75` 项验证目标，默认无限精度整数下 0 超时；`prelude_proof_machine_int` 下 99/108 通过，9 项非线性算术目标超时）**，以及 **独立的 `SQLite 3.45.1` 差分一致性验证（`108/108` 通过）**。

> **版本说明**：MoonBit 1.0 正式版之前，mooncakes.io 只接受主版本为 `0` 的包，因此注册表以 **`XinOrigin/sqlopt@0.13.0`** 发布，内容与 GitHub 发布 **`v1.3.0`** 完全一致。`moon add XinOrigin/sqlopt` 会安装 `0.13.0`。

---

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

## 快速开始（Quickstart）

下面的代码与 [`README.mbt.md`](README.mbt.md) 中的 `mbt check` 代码块一致，会在 `moon test` 期间于 `wasm`、`wasm-gc`、`js`、`native` 四个后端上编译并执行：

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

`db.explain(sql, level=O7_HolisticFusion, analyze=true)` 会输出逻辑计划、物理计划与执行统计（`output_rows`、`rows_scanned`、`join_cmps`、`hash_probes`、`subq_evals`、`total_work`、`logical_work`）。更多步骤（建表 → `ANALYZE` → 查询 → 对比 `O0`/`O7` → `EXPLAIN ANALYZE` → 浏览器工作台）见 [`docs/quickstart-zh.md`](docs/quickstart-zh.md)。

---

## 实测 8 阶优化进展（每一轮均 ≥ 30% 提速）

在 12 条倾斜 TPC-H 分析查询套件上实测（`scale=1`：`1,040` 行，`moon bench` 10 批 `mean ± σ`；`scale=2`：`2,050` 行，用于 `Work` 与 `Logical Work`；相对 `O0_Baseline` 的逐位等价性已在 `73/73` 项测试 × `4` 个后端 = `292/292` 次执行以及 `108/108` 条外部 `SQLite 3.45.1` 预言机查询上验证）：

| 轮次 | 优化级别 | 新增核心优化 | `native`（`moon bench`） | 轮次降幅（`native`） | `wasm-gc`（`moon bench`） | 轮次降幅（`wasm-gc`） | `scale=2` Work |
| :---: | :--- | :--- | ---: | :---: | ---: | :---: | ---: |
| **0** | `O0_Baseline` | 词法 `NestedLoopJoin` 参考实现（oracle） | `247.19 ms` | 基线 | `261.18 ms` | 基线 | `9,784,105` |
| **1** | `O1_Rewrite` | 6 态 `NullAbs` `LEFT->INNER`、`EXISTS`/`IN`/`NOT EXISTS` 解嵌套、下推与列裁剪 | `48.54 ms` | **-80.4%** | `45.23 ms` | **-82.7%** | `2,944,038`（**-69.9%**） |
| **2** | `O2_Physical` | 规范化 `Int`/`Float` 键哈希、小表构建 `PHashJoin`、流式 `Semi`/`Anti` | `2.59 ms` | **-94.7%** | `2.18 ms` | **-95.2%** | `68,401`（**-97.7%**） |
| **3** | `O3_DPhypCBO` | MCV + 16 桶直方图、`DPhyp` 超图稠密连接、Bloom64 运行时过滤 | `1.23 ms` | **-52.5%** | `1.11 ms` | **-49.1%** | `36,254`（**-47.0%**） |
| **4** | `O4_Cascades` | 自顶向下 `Memo`、`OrderSpec`（`RangeScan` → `PMergeJoin` → Top-K `StreamAgg`）、B&B 剪枝 | `794.59 µs` | **-35.4%** | `718.62 µs` | **-35.3%** | `21,536`（**-40.6%**） |
| **5** | `O5_Vectorized` | `#valtype` Arena（规划耗时 `-54.5%` / `-54.1%`）+ 进位涟漪 `DPhyp` + 64-bit SWAR | `222.46 µs` | **-72.0%** | `215.11 µs` | **-70.1%** | `520`（**-97.6%**） |
| **6** | `O6_LateMat` | `SelBatch` 延迟物化、64 行 ZoneMap、`ClusteredCSR`、`FAffineMul`、死槽裁剪 | `154.91 µs` | **-30.4%** | `123.26 µs` | **-42.7%** | `359`（**-31.0%**） |
| **7–8** | `O7_HolisticFusion` | 无数据 `HolisticProgram` IR、`ColIndex` `LProbePK`、惰性 `UnclusteredCSR`、有序 `StrCol` `PStrCmp`、位掩码重写（规划较 `O5` `-40.6%` / `-42.9%`） | **`87.59 µs`** | **-43.5%** | **`78.61 µs`** | **-36.2%** | **`101`（-71.9%）** |
| **总计** | **`O0` → `O7`** | **累计实测加速** | **`2,822.1×`** | **全部 ≥ 30%** | **`3,322.5×`** | **全部 ≥ 30%** | **工作量减少 `96,872.3×`** |

在 `scale=2`（`2,050` 基础行，`moon run cmd/main --target native --release`）下，12 条查询的执行延迟从 **`967,394.9 µs`（`O0`）降至 `126.1 µs`（`O7`，快 `7,669.3×`）**；算子工作量降至 **`101`**（较 `O6` `-71.9%`，较 Round 7 `-49.2%`）；统一元组级 `Logical Work` 降至 **`4,576`**（较 `O6` `-66.5%`）；规划器延迟下降 **`-78.0%`**（`O4` `1,740.1 µs` → `O7` `382.9 µs`，较 `O6` `-48.1%`）。在更大规模因子下（`SF=20` / `SF=50`），`O7` 相对 `O6` 分别快 **`-36.5%`**（`914.7 µs` vs `1.44 ms`）与 **`-36.0%`**（`2.24 ms` vs `3.50 ms`），端到端 `parse + bind + plan + exec` 下降 **`-30.5%`**（`1.64 ms` → `1.14 ms`）。完整数据见 [`BENCHMARK.md`](BENCHMARK.md)、[`CONFORMANCE.md`](CONFORMANCE.md) 与 [`docs/audits/`](docs/audits/)。

---

## 架构总览

| 包 | 职责 |
| :--- | :--- |
| [`types/`](types/) | ANSI 三值逻辑 `Value`、`Catalog`、`ColTable` / `ColVec`（64-bit SWAR 位图、字典序有序 `StrCol`、64 行 ZoneMap/Bloom 摘要、`ColIndex` [`DenseIdentityPK` / `UniqueDirect` / `MultiCSR`]、$O(1)$ `ClusteredCSR`、自适应按需 `UnclusteredCSR`，以及双口径 `ExecStats` [`total_work()` 与 `logical_work()`]）。 |
| [`sql/`](sql/) | 零依赖流式 LL(1) SQL 词法分析器、Pratt 表达式解析器（`CASE WHEN`、`COALESCE`、`BETWEEN`、`IN`、`EXISTS`），以及 `SELECT`/`CREATE`/`INSERT`/`ANALYZE`/`EXPLAIN` 解析器。 |
| [`plan/`](plan/) | `#valtype` `ColId` 与 64-bit `RelSet`、名称绑定器、`LogicalPlan`、`PhysicalPlan`、无数据 `HolisticProgram` IR（`holistic_ir.mbt`，含 `PStrCmp`）与 `EXPLAIN` 格式化器。 |
| [`stats/`](stats/) | 无排序列式 `ANALYZE`（`ndv`、`is_sorted_asc`、Top-K `mcv`、16 桶等深 `histogram`）、区间融合范围选择率，以及 Z3 有界连接基数估计（`containment_join_card`、`semi_join_card_bound`）。 |
| [`optimizer/`](optimizer/) | 八阶渐进优化器（`O0_Baseline` → `O7_HolisticFusion`）：6 态 `NullAbs` 与 `UInt64` 位掩码重写（`rewrite.mbt`）、`DPhyp` 超图稠密连接（`dphyp.mbt`）、Columbia/Cascades `Memo`（`cascades.mbt`）、`#valtype` 扁平数组 Arena 与全阶段优化（`vectorized.mbt`）。 |
| [`exec/`](exec/) | 参考行执行器（`executor.mbt`）、64-bit SWAR 列式引擎（`columnar.mbt`）、延迟物化 `ClusteredCSR` + `FAffineMul` 引擎（`latemat.mbt`），以及带 `LProbePK`、`LProbeUnclusteredCSR`、`BPStrCmp` 与无装箱 `HAVING`/Top-K 的融合推送管线（`holistic.mbt`）。 |
| [`verified/`](verified/) | 27 个生产直连定理，覆盖优化器、6 态 `NullAbs`、6 算子 `IntZoneMap`、循环不变式二分查找、`DenseIdentityPK`、`ClusteredCSR`、有序字典与 Top-K（`invariants.mbt` + `specs.mbtp`，经 `moon prove --deny-warn verified` 证毕 **`75/75`** 项验证目标，`prelude_proof_machine_int` 下 99/108 通过，9 项非线性算术目标超时）。 |
| [`bench_suite/`](bench_suite/) | 确定性倾斜 7 表 TPC-H 负载（`Q01`–`Q12`，`30 + 1,010 * s` 行）+ 315 行对抗式 SQL 生成器（`diff_fuzzer.mbt`），用于 QuickCheck 差分模糊测试。 |
| [`web_api/`](web_api/) & [`web/`](web/) | `#export_name` WasmGC `js-string` 外部库桥接（**`515 KB`** `.wasm` / **`183 KB`** gz，零 JS 胶水）+ 自包含浏览器 SQL 计划浏览器（`web/index.html`）。 |

---

## 验证命令

```bash
# 1. 检查格式、接口与四后端零警告编译
moon fmt --check
moon check --deny-warn --target all

# 2. 运行全部 73 项单元测试、卡特兰数最优性证明、README doctest 与 315 行 QuickCheck 模糊查询
moon test --deny-warn --target all

# 3. 形式化验证全部 27 个生产直连定理（75/75 项 Z3 验证目标，需要 Why3 + Z3）
moon prove --deny-warn verified

# 4. 运行完整 8 阶 TPC-H 进展 CLI 与统计基准（SF=1、SF=20、SF=50、E2E）
moon run cmd/main --target native --release
moon bench --target native --release
moon bench --target wasm-gc --release

# 5. 运行独立的 SQLite 3.45.1 外部差分一致性验证（108/108 条查询）
moon build cmd/main --target native --release
python3 scripts/sqlite_conformance.py

# 6. 本地启动零胶水 WasmGC 浏览器工作台（web/index.html）
python3 -m http.server 8080 -d web
```

> `moon prove` 需要本机安装 Why3 与 Z3（CI 在 Ubuntu 上通过 `apt-get install -y z3` 安装）。其余命令在 macOS / Linux / Windows 上均可直接运行。

---

## 在线 Demo 与浏览器工作台

- **在线 Demo**：**https://xinorigin.github.io/sqlopt/**（由 GitHub Pages 部署 `web/`）
- **本地启动**：`python3 -m http.server 8080 -d web`，然后打开 `http://localhost:8080/`

工作台直接加载 `web/sqlopt_engine.wasm`（`515 KB` / `183 KB` gzip），无需任何 JS 胶水或 CDN。页面提供 12 条 TPC-H 预设查询（`SF=1/2/3/5`）、可编辑 SQL 编辑器（`Ctrl/⌘+Enter` 运行）、`O0` → `O8` 多阶计划卡片、`Physical Plan` / `Logical Plan` / `O0 vs O8 Diff` 视图、`Batch Ops` 与 `Logical Work` 遥测、`ANALYZE` 目录统计（NDV、聚簇键、Top-K MCV、16 桶直方图），以及可执行 `CREATE TABLE` / `INSERT` / `ANALYZE` 的自定义 DDL 草稿区。详细操作步骤见 [`docs/quickstart-zh.md`](docs/quickstart-zh.md#7-浏览器工作台使用说明)。

---

## 文档索引

- [`docs/quickstart-zh.md`](docs/quickstart-zh.md) — 中文逐步教程：从 `CREATE TABLE` 到 `EXPLAIN ANALYZE`，以及浏览器工作台使用说明。
- [`README.mbt.md`](README.mbt.md) — 英文主 README（含可运行的 `mbt check` Quickstart）。
- [`BENCHMARK.md`](BENCHMARK.md) — 完整 `O0..O7` `native` & `wasm-gc` `moon bench` 进展、`SF=20`/`SF=50` 扩展性、E2E 延迟、三阶段规划器吞吐与逐查询 `scale=2` 数据表。
- [`CONFORMANCE.md`](CONFORMANCE.md) — `SQLite 3.45.1` 自动差分一致性报告（12 条 TPC-H + 96 条对抗式 3VL/NULL 查询，`108/108` PASS）。
- [`DESIGN.md`](DESIGN.md) — 深入解析 6 态 `NullAbs`、`DPhyp`、Cascades `Memo`、SWAR、`ColIndex`/`ClusteredCSR`/`UnclusteredCSR`、`HolisticProgram` 推送融合、`75/75` Z3 验证目标与 `Audit-0`..`Audit-8`。
- [`SKILL.md`](SKILL.md) — MoonBit AI Agent 集成指南。
- [`ROADMAP.md`](ROADMAP.md) — `v1.4.0` / `v1.5.0` 开发路线图与开放工作项。
- [`PROPOSAL.md`](PROPOSAL.md) — 2026-12 MoonBit 开源黑客松参赛申报与验收核对单。
- [`CHANGELOG.md`](CHANGELOG.md) — 版本变更记录。
- [`docs/audits/`](docs/audits/) — 各轮优化与最终验收审计报告。
- [`LICENSE`](LICENSE) — Apache-2.0。

---

## 路线图与贡献

计划中的工作见 [`ROADMAP.md`](ROADMAP.md) 与 [open issues](https://github.com/XinOrigin/sqlopt/issues)。欢迎贡献——提交 PR 前请先运行：

```bash
moon fmt --check
moon check --deny-warn --target all
moon test --deny-warn --target all
moon build cmd/main --target native --release && python3 scripts/sqlite_conformance.py
```
