# 2026 MoonBit 线上开源黑客松（12 月赛季）参赛申报与验收指南（`sqlopt v1.5.0`，mooncakes.io 发布为 `0.15.0`）

本文档提供可直接复制粘贴至 **2026 MoonBit 线上开源黑客松（12 月赛季）飞书初审报名表** 的完整立项文案，以及确保稳拿 **初审 300 元 MoonBit365 Token** + **终审 500 元完赛现金支持** 并冲击 **季度大奖（3,000–12,000 元）** 的逐项验收核对单。

---

## 一、飞书初审申报表（可直接复制填写）

### 1. 项目名称
`sqlopt` — 纯 MoonBit 基于代价的 SQL 查询优化器（Cascades + `DPhyp`）、`ColIndex`/`ClusteredCSR` 列式引擎与全阶段融合推送执行引擎

### 2. 一句话简介
零外部依赖的纯 MoonBit 分析型 SQL 查询优化器与列式向量化引擎，完整实现 `O0..O8` 九阶优化体系（含 `O8_CompiledPipeline` 扁平编译管线；6 态 `NullAbs` 代数重写 / 子查询解嵌套、无排序列式 `ANALYZE` + MCV/16 桶等深直方图、`DPhyp` 超图稠密连接枚举、Columbia/Cascades 自顶向下 `Memo`、`#valtype` 扁平 Arena + 64-bit SWAR、64 行 ZoneMap + `ClusteredCSR` / `ColIndex` 主键直寻址 + 自适应按需 `UnclusteredCSR` + 有序字典字符串区间裁剪、无数据快照 `HolisticProgram` 全阶段融合推送 IR；Round 10 新增 `RIGHT`/`FULL OUTER`/`NATURAL` JOIN、`CREATE VIEW`、`INSERT ... SELECT`、窗口函数、`WITH` 列别名、`UNION DISTINCT`、`WITH RECURSIVE`，以及 IN-list 哈希集合、`LIKE 'prefix%'` 范围重写、`IS NULL` 有效位图探测、有界 Top-K 堆），并通过 `moon prove`（Why3 + Z3）证毕 **92/92** 项验证目标（44 个生产直连定理，默认无限精度整数下 0 超时；`prelude_proof_machine_int` 机器整数溢出检查下 116/125 通过，9 项非线性算术目标超时）及 **SQLite 3.45.1** 外部独立差分预言机 **180/180** 全部一致（12 条 TPC-H + 168 条对抗式，O0/O7/O8），并通过 30 条泛化抗过拟合查询 `G01–G30` 门禁；全量支持 `wasm-gc`（**596,650 B raw / 209,928 B gzip** 零 JS 胶水直连加载）/ `wasm` / `js` / `native` 四大后端与浏览器实时交互工作台；发布目标为 mooncakes.io `XinOrigin/sqlopt@0.15.0`（内容与 GitHub `v1.5.0` 一致）。

### 3. 生态查重与立项价值说明（防“生态重叠”驳回核心段）
经对 `mooncakes.io` 检索核验：现有 SQL 相关包主要是 SQLite C FFI 绑定或简易 SQL 字符串拼接器，未发现纯 MoonBit 原生实现的 Cost-Based SQL Query Optimizer（Cascades Memo + `DPhyp` 超图枚举 + 直方图代价模型 + `ColIndex`/`ClusteredCSR` / ZoneMap + 全阶段融合推送引擎），**生态重叠度为 0**。
数据库查询优化器本质上是 **代数 AST 模式匹配重写 + `#valtype` 位集动态规划 + 多属性图搜索 + 形式化边界证明** 的复合编译器问题，天然契合 MoonBit 的代数数据类型模式匹配、`#valtype` 零装箱值类型、`FixedArray` 紧凑内存布局、`wasm-gc` 极小体积以及 `moon prove` 形式化验证能力，为 MoonBit 浏览器端嵌入式 OLAP、边缘数据分析与编译器教学提供基础设施级空白填补。

### 4. 核心技术亮点与量化指标
1. **九阶连续可复现优化（`O0_Baseline` → `O8_CompiledPipeline`，总加速 2,912.5×–3,900.2×，操作工作量削减 96,872.4×）**：
   - `O0_Baseline` → `O1_Rewrite`（6 态 `NullAbs` + 关联子查询解嵌套 + 谓词下推/列裁剪）：`moon bench` **`-79.0%` (`native`) / `-82.2%` (`wasm-gc`)**
   - `O1_Rewrite` → `O2_Physical`（跨类型精确哈希 + 小表建表 `PHashJoin` + `Semi`/`Anti` 流式连接）：**`-93.8%` (`native`) / `-94.9%` (`wasm-gc`)**
   - `O2_Physical` → `O3_DPhypCBO`（Top-K MCV + 16 桶等深直方图 + `DPhyp` 超图连接重排 + 动态 Bloom64 运行时过滤）：**`-55.8%` (`native`) / `-50.3%` (`wasm-gc`)**
   - `O3_DPhypCBO` → `O4_Cascades`（Cascades `Memo` + `OrderSpec` 有趣序传播 + 聚簇二分 `RangeScan` + 跳跃式 `PMergeJoin` + Top-K `StreamAggregate`）：**`-39.5%` (`native`) / `-38.4%` (`wasm-gc`)**
   - `O4_Cascades` → `O5_Vectorized`（`#valtype` 扁平数组 Memo Arena + 补码进位涟漪 `(sub - nb) & nb` + 64-bit SWAR 位图列式执行）：**`-73.4%` (`native`) / `-78.4%` (`wasm-gc`)**
   - `O5_Vectorized` → `O6_LateMat`（`SelBatch` 延迟物化 + 64 行 ZoneMap/Bloom 裁剪 + `ClusteredCSR` $O(1)$ 索引连接 + 通用双线性核 `FAffineMul` + 死槽裁剪 + 直寻址完美哈希）：**`-31.1%` (`native`) / `-26.4%` (`wasm-gc`)**
   - `O6_LateMat` → `O7_HolisticFusion`（无数据快照 `HolisticProgram` IR + `UInt64` 零分配位掩码重写 + `ColIndex` `LProbePK` + 自适应按需 `UnclusteredCSR` + 有序 `StrCol` 字典 `PStrCmp` + 无装箱 `HAVING`/Top-K）：**`-46.3%` (`native`, `28.93 µs`) / `-42.1%` (`wasm-gc`, `22.81 µs`)**；`scale=2` 执行 **`40.7 µs`**、work **`101`**、logical **`4,576`**（累计 `O0→O7` 快 **`7,768.1×`**、工作量减少 **`96,872.4×`**、逻辑工作量减少 **`1,022.0×`**）；`SF=20`/`SF=50` 相对 `O6` 快 **`-57.8%` / `-57.2%`**（`native`）与 **`-43.1%` / `-41.0%`**（`wasm-gc`）；端到端 `parse+bind+plan+exec` 快 **`-31.5%`**（`native`）/ **`-28.0%`**（`wasm-gc`）；规划器较 `O4` 再降 **`-70.6%`**（`native`, `136.86 µs`）/ **`-71.6%`**（`wasm-gc`, `100.17 µs`）。
   - `O7_HolisticFusion` → `O8_CompiledPipeline`（扁平 `#valtype` `CPred`/`CStep` 编译管线，O7 回退；确定性 work/logical 与 O7 完全一致）：**`+0.2%` (`native`, `28.98 µs`) / `-0.3%` (`wasm-gc`, `22.75 µs`)**；`scale=2` 执行 **`37.7 µs`**、work **`101`**、logical **`4,576`**；`SF=20`/`SF=50` 相对 `O7` 快 **`-21.1%` / `-14.0%`**（`native`）与 **`-14.6%` / `-10.1%`**（`wasm-gc`）。
   - Round 10 SQL 表面与优化器规则：`RIGHT`/`FULL OUTER`/`NATURAL` JOIN、`CREATE VIEW`、`INSERT ... SELECT`、窗口函数（`ROW_NUMBER`/`RANK`/`SUM`/`AVG`/`COUNT OVER`）、`WITH` 列别名、`UNION DISTINCT`、`WITH RECURSIVE`；IN-list 哈希集合、`LIKE 'prefix%'` 范围重写、`IS NULL` 有效位图探测、有界 Top-K 堆。
2. **形式化验证 + 外部 SQLite 预言机 + 差分模糊测试 + 卡特兰数最优性四重保障**：
   - **`moon prove` 形式化证明**（`verified/invariants.mbt` + `verified/specs.mbtp`）：`Why3 + Z3` 自动证毕 **92/92** 项验证目标（**44 个生产直连定理函数**，在默认无限精度整数下 0 超时；`prelude_proof_machine_int` `Int32` 机器整数溢出检查下 116/125 通过，9 项非线性算术目标超时，覆盖选择率单调性/De Morgan 闭包、连接基数上界、6 态 `NullAbs` 三值逻辑完备性、Cascades 与 Order-Aware 全称量化剪枝、SWAR 位图字数、`lower_bound`/`upper_bound` 有序分区循环不变式、6 算子三态 `IntZoneMap`、`DenseIdentityPK` / 直寻址 / CSR / 有序字典阈值 / Top-K 切片防溢出边界、IN-list 哈希探测与 3VL、`LIKE` 前缀后继/范围/`NOT LIKE` 3VL、`IS NULL` 补集/3VL、`UNION ALL` 线性长度、集合归并终止、窗口分区/帧/`RANK`/`ROW_NUMBER`）。
   - **SQLite 3.45.1 外部独立一致性预言机**（`scripts/sqlite_conformance.py` + `CONFORMANCE.md`）：对全部 12 条 TPC-H 查询及 168 条对抗性三值逻辑/`NULL`/外连接/子查询/`ORDER BY`/`LIMIT`/`USING`/CTE/集合运算/窗口函数/视图/`INSERT ... SELECT` 用例严格验证 `SQLite 3.45.1 === O0_Baseline === O7_HolisticFusion === O8_CompiledPipeline` **180/180（100%）一致**（最大浮点误差 `3.63e-16`）。
   - **泛化抗过拟合门禁 `G01–G30`**（`scripts/genbench_gate.py` + `docs/genbench_baseline.md`）：30 条独立查询（`SF=50`）验证 `O7 === O0`、`O8 === O7` 逐查询 work/logical/rows 一致；`O7` work `694,353` / logical `810,471`（14/30 命中 HolisticProgram），`SF=2` 下相对 `O0` 减少 `-99.42%` work / `-98.30%` logical。
   - **卡特兰数暴力穷举最优性预言机**：在链式、星型、环状及三元超边连接图上穷举全部稠密连接树，验证 `DPhyp` 100% 命中全局最低代价解。
   - **315 行对抗式 QuickCheck 差分模糊测试**：每次全后端 `moon test --deny-warn --target all` 执行 **248/248** 项测试（4 目标共 **992/992** 次执行），包含跨 `O0..O8` 的 150 种子随机对抗 SQL 差分测试与 Round 10 全边界单元测试。
3. **全四后端零警告 + 零 JS 胶水 WasmGC 浏览器工作台（`web/index.html`）**：
   - `wasm`、`wasm-gc`、`js`、`native` 全部通过 `moon check --deny-warn` 与 `moon test --deny-warn`；`web/sqlopt_engine.wasm` 经 `moon-wasm-opt -Oz --strip-debug --strip-producers` 仅 **`596,650 B`（`209,928 B` gzip，`582.7 KiB` / `205.0 KiB`）**，直接通过浏览器原生 WasmGC `js-string` 内置加载，实时对比 `O0..O8` 9 档计划、`Batch Ops` 与统一元组级 `Logical Work`；5 个导出、12 条 TPC-H 预设 + 10 条 Round 10 特性预设，Node 22 冒烟验证 9 档与 19 条特性查询（含视图/`INSERT ... SELECT`；`WITH RECURSIVE` 由四后端测试覆盖）。

---

## 二、奖金领取与终审提交核对单（务必逐条确认）

- [x] **1. 公开 GitHub 仓库已创建**：`https://github.com/XinOrigin/sqlopt`（Apache-2.0 协议已内置于 `LICENSE` 与 `moon.mod`；`moon.mod` 的 `name` 已改为 `XinOrigin/sqlopt`、`repository` 已指向真实 GitHub URL）。
  - 说明：`v1.3.0` 压缩包内未包含 `.git` 目录，因此仓库以 `v1.3.0` 快照作为基线提交（baseline commit），**本期新增工作全部通过后续独立提交 / PR 记录**，满足“已有项目须有当期实质新增工作、保留连续可追踪提交记录”的要求。
  - 切勿 `git commit --amend` 或 squash 已有提交；后续每个功能点单独提交并关联 Issue / PR。
- [ ] **2. 加入官方选手群并修改群昵称**：按照 12 月赛事页面要求加入赛事群，将群昵称改为 `XinOrigin`（GitHub ID，避免影响奖金发放）。
- [ ] **3. 注册并登录 MoonBit365**：使用飞书报名时填写的 GitHub 账号 `XinOrigin` 注册并登录 MoonBit365，否则无法发放 300 元 Token。
- [ ] **4. 提交飞书初审报名表**：使用本文档第一节文案填写（表单最多可提交 3 次，可修改）。
- [x] **5. 发布到 mooncakes.io（历史版本）**：已执行 `moon login`（GitHub 账号 `XinOrigin`）。注册表在 MoonBit 1.0 正式版前只接受主版本为 `0` 的包，因此已发布 **`XinOrigin/sqlopt@0.14.0`**（内容与 GitHub `v1.4.0` 一致）与 **`0.13.0`**（对应 `v1.3.0`）。
- [ ] **5b. 发布 `0.15.0` / `v1.5.0`**：`moon.mod` 已设为 `0.15.0`，`moon publish --dry-run` 通过；待 R10-W4-05 执行 `moon publish`、打 tag `v1.5.0`、创建 GitHub Release，并按 CHANGELOG/ROADMAP 核对 mooncakes API、Pages 与 `moon add` 安装。
- [x] **6. GitHub Actions 与 GitHub Pages 已配置**：
  - `.github/workflows/ci.yml`：Ubuntu / macOS / Windows 三平台 4 后端矩阵测试 + Windows MSVC native + `z3` `moon prove` + Node 22 WasmGC `js-string` 冒烟测试 + `scripts/sqlite_conformance.py`（`--levels O0,O7,O8`）+ `scripts/genbench_gate.py`（`G01–G30`）全自动流水线（Round 10 门禁更新由 R10-W4-02 完成）。
  - `.github/workflows/pages.yml`：将 `web/` 部署到 GitHub Pages，在线 Live Demo：`https://xinorigin.github.io/sqlopt/`。
- [x] **7. 十二月赛季实质新增工作（`v1.5.0`）**：按 [`ROADMAP.md`](ROADMAP.md) 完成 Round 10 SQL 表面（`RIGHT`/`FULL OUTER`/`NATURAL` JOIN、`CREATE VIEW`、`INSERT ... SELECT`、窗口函数、`WITH` 列别名、`UNION DISTINCT`、`WITH RECURSIVE`）、优化器规则（IN-list 哈希集合、`LIKE` 前缀范围、`IS NULL` 探测、Top-K 堆）、17 个新 `moon prove` 定理（44 定理 / 92 目标）、`A97–A168`（180/180）、`G21–G30`（30 条 genbench）、WasmGC 重建与文档更新；发布目标 `0.15.0` / `v1.5.0`（R10-W4-05）。
- [ ] **8. 提交初审 → 领取 300 元 Token → 提交结项验收 → 领取 500 元现金支持 → 参与季度优秀项目评选**。
