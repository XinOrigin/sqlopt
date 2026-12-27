# sqlopt 项目提案书 · 纯 MoonBit 代价优化器与列式 SQL 执行引擎

**2026 年 MoonBit 线上开源黑客松 · 十二月赛季**

| 项目信息 | 内容 |
| --- | --- |
| 公开仓库 | [XinOrigin/sqlopt](https://github.com/XinOrigin/sqlopt) |
| 申报基线 | Git 标签 [v1.5.0](https://github.com/XinOrigin/sqlopt/tree/v1.5.0) 指向 `e691dfc`，对应 [moon.mod](moon.mod) 中的 `XinOrigin/sqlopt@0.15.0` |
| 交付物 | MoonBit 库、原生 CLI、[WasmGC 工作台](web/index.html)、测试与证明、可复现的差分和基准报告 |
| 开源与披露 | [Apache-2.0](LICENSE) · [归属和外部工具说明](NOTICE) · [AI 使用披露](AI_USAGE.md) |

## 一、问题与目标

浏览器内的分析应用需要在有限内存中完成多表连接、过滤与聚合。连接顺序会改变中间结果的规模，而看似合理的谓词下推也可能改变含 `NULL` 的结果。开发者需要同时回答两个问题——优化省掉了哪些工作，查询结果是否仍然正确？

sqlopt 用纯 MoonBit 实现从 SQL 文本到结果行的完整路径。应用可嵌入 `Database`，教学和研究场景可对同一查询切换九档优化，检查逻辑计划、物理计划、工作量和结果。验收重点是能复现计划变化，能用外部数据库交叉检查语义，能分辨哪些输入受益、哪些需要回退。

## 二、本期增量与核心创新

本项目延续既有代码。可从 [v1.3.0 到 v1.4.0](https://github.com/XinOrigin/sqlopt/compare/v1.3.0...v1.4.0) 追踪 `WITH`、集合运算、`JOIN ... USING` 与 O8 原型，再从 [v1.4.0 到 v1.5.0](https://github.com/XinOrigin/sqlopt/compare/v1.4.0...v1.5.0) 核对 Round 10 的增量。

- **SQL 功能。** 新增 `RIGHT`、`FULL OUTER`、`NATURAL JOIN`，支持 `CREATE VIEW`、`INSERT ... SELECT`、窗口排名与聚合、`WITH` 列别名、`UNION DISTINCT` 和顶层 `WITH RECURSIVE`。
- **执行规则。** 纯整数字面量 `IN` 列表达到 8 项时可使用[哈希集合](exec/round10_inlist.mbt)。其他优化包括 `LIKE` 前缀范围重写、`IS NULL` 有效位图探测和 `ORDER BY ... LIMIT` 有界堆。例如，差分用例 `A140` 的 `WHERE s LIKE 'ab%'` 可[改写](optimizer/round10_like.mbt)为 `WHERE s >= 'ab' AND s < 'ac'`。`A143` 中的 `LIKE 'ab_'` 含单字符通配符，保留原匹配逻辑。
- **验证增量。** [变更记录](CHANGELOG.md)列出新增的 17 个定理函数、72 条 SQLite 用例（`A97–A168`）和 10 条泛化查询（`G21–G30`）。提交 `310e1da`、`2983ced`、`4345128` 分别提供重写证明、差分测试和泛化测试的实现记录。

项目的技术贡献在于把公开的搜索算法、列式执行和可核验的语义约束结合起来。以[快速入门](README.mbt.md)中的部门查询为例，`LEFT JOIN` 后的 `WHERE e.salary > 100.0` 会排除右表补出的空值行。优化器可据此改用内连接。若把该条件移到 `ON` 中，仍须保留未匹配的部门。[差分用例 A09 与 A10](CONFORMANCE.md)用 `e.active = TRUE` 验证同一原则，条件放在 `ON` 时返回 4 行，放在 `WHERE` 时返回 2 行。

## 三、技术架构与 O0..O8

[解析器](sql/)构建语法树，[绑定器](plan/binder.mbt)解析列、作用域和视图，[统计模块](stats/)提供基数估计。[优化器](optimizer/)选择计划，[执行器](exec/)读取列或行并返回结果和计数。下表各档均可单独选择，名称取自 [OptLevel](plan/plans.mbt)。

| 档位 | 主要机制 | 评审可观察的变化 |
| --- | --- | --- |
| `O0_Baseline` | 按书写顺序逐行执行嵌套循环连接 | 提供内部对照结果和工作量 |
| `O1_Rewrite` | 六态 `NullAbs` 分析、子查询解嵌套、谓词下推和列裁剪 | 满足拒绝空值条件时，左连接可转为内连接 |
| `O2_Physical` | 提取等值键，选择较小的构建侧，采用哈希连接及半连接、反连接 | 减少两表逐行配对 |
| `O3_DPhypCBO` | 高频值、16 桶等深直方图、DPhyp 超图枚举和运行时过滤 | 根据基数估计重排多表连接 |
| `O4_Cascades` | 以 Memo 保存等价方案，按 `OrderSpec` 搜索并剪枝 | 复用已有顺序，省去冗余排序 |
| `O5_Vectorized` | `#valtype` 扁平数组与 64 位 SWAR 位图 | 批量判断列值是否有效 |
| `O6_LateMat` | `SelBatch` 延迟物化、64 行 ZoneMap、`ClusteredCSR` | 跳过无关数据块，按需读取列值 |
| `O7_HolisticFusion` | `HolisticProgram` 不保存数据快照，结合 `ColIndex` 和按需构建的 `UnclusteredCSR` | 在一条推送管线中完成过滤、连接和聚合 |
| `O8_CompiledPipeline` | 把支持的谓词和步骤编译成 `CPred`、`CStep` 扁平数组 | 无法编译的形态回退至 O7，保留对照能力 |

## 四、验收 9 项标准逐项自查

下表依据[申报清单](PROPOSAL.md)、[早期验收审计](docs/audits/final_acceptance_audit.md)和[本版核对单](docs/release-0.15.0-checklist.md)归纳项目自查项。技术结论引用本版仓库记录，正式验收以主办方当期细则为准。

| 序号 | 验收项 | 自查结果与证据 | 仍需核对 |
| --- | --- | --- | --- |
| 1 | 项目价值与生态差异 | **有实现依据**。同一 MoonBit 库提供可切换的代价优化器、列式执行和计划对照，见[设计文档](DESIGN.md)。 | 提交前复查 mooncakes.io 同类包，保留差异说明 |
| 2 | MoonBit 实现、当期增量与提交历史 | **可追溯**。引擎只依赖本模块和 MoonBit 核心库，见[模块配置](moon.mod)和[包配置](moon.pkg)。上文两个版本区间可逐提交核验。 | 确认公开仓库可访问并保留历史 |
| 3 | 开源许可、署名和 AI 透明度 | **文档已备**。[LICENSE](LICENSE)、[NOTICE](NOTICE)、[AI_USAGE.md](AI_USAGE.md) 分别说明授权、算法与外部工具边界、辅助研发和审阅责任。 | 由维护者确认归属和披露范围 |
| 4 | 工具链、格式与公共接口 | **基线通过**。发布核对单记录 `moon fmt --check` 通过，`moon info` 未产生 `.mbti` 差异。 | 在送审版本核实 `moonc >= 1.0.0-rc3` 并复跑 |
| 5 | 多平台 CI、编译与构建 | **已配置，基线构建通过**。[CI](.github/workflows/ci.yml) 配置 Linux、macOS、Windows，四后端执行严格警告检查与 Release 构建。 | 核对送审提交对应的 Actions 结果 |
| 6 | 自动化测试与回归 | **基线通过**。`wasm`、`wasm-gc`、`js`、`native` 各 248/248 项，共 992/992 次执行。包含文档示例、[随机差分](sqlopt_round9_test.mbt)和[泛化测试](sqlopt_genbench_test.mbt)。 | 对照[工作量基线](bench_suite/genbench_baseline.json)复查回归结果 |
| 7 | 外部一致性和形式化验证 | **差分与默认证明通过，机器整数仍有超时**。[SQLite 报告](CONFORMANCE.md)为 180/180，[证明代码](verified/invariants.mbt)记录默认 92/92、机器整数 116/125。 | 9 个超时目标仍未证毕 |
| 8 | 文档、示例与可运行演示 | **本地可复现**。[中文教程](docs/quickstart-zh.md)、[可执行示例](README.mbt.md)和[工作台](web/index.html)覆盖接入、计划和结果对照。 | 补齐文档入口，核验 [Pages](.github/workflows/pages.yml) 部署与在线演示 |
| 9 | 发版、打包与安装 | **本地标签和元数据已核对**。[发布记录](CHANGELOG.md)列出 `0.15.0`，发布核对单记录预演成功。 | 核对 [GitHub Release](https://github.com/XinOrigin/sqlopt/releases/tag/v1.5.0)、[包页面](https://mooncakes.io/docs/XinOrigin/sqlopt)、归档内容与全新项目安装 |

**申报手续。** 按 [PROPOSAL.md](PROPOSAL.md) 第 1、5、5b、6、7 项复核公开仓库、历史包与当前包、CI 和 Pages、本期增量。第 2、3、4、8 项涉及选手群昵称、MoonBit365 账号、飞书初审与结项提交，由参赛者在赛事平台确认。仓库记录无法代替报名回执或验收结论。

## 五、实测结果及适用范围

**正确性。** [差分脚本](scripts/sqlite_conformance.py)让 O0、O7、O8 分别与 SQLite 3.45.1 比较。12 条 TPC-H 风格分析查询和 168 条对抗用例合计 **180/180（100%）** 一致。测试启用区分大小写的 `LIKE`，对齐可空排序键的空值顺序。无顶层 `ORDER BY` 时按多重集比较。浮点容差为 `abs(a-b) <= 1e-9 * max(1, abs(a), abs(b))`，最大观测归一化偏差为 `3.63e-16`。结论限于报告列出的用例。

**证明。** [规格](verified/specs.mbtp)和[实现](verified/invariants.mbt)覆盖选择率、连接基数、剪枝、位图、索引、集合与窗口等局部性质。44 个定理函数在默认无界整数模型下产生 92 个目标，全部证毕。启用 `prelude_proof_machine_int` 后，125 个目标中 116 个证毕，其余 9 个非线性算术目标超时。完整 SQL 引擎的正确性仍需结合测试与审查判断。

**性能。** [基准报告](BENCHMARK.md)第 2 节使用共享 Linux x86_64 环境、12 条查询、`scale=1`（1,040 行），按 10 批次统计。表内为整组查询的平均耗时。[执行基准](sqlopt_bench_test.mbt)在计时前生成计划，端到端基准另计解析、绑定和规划。

| 计时范围 | O0 | O7 | O8 |
| --- | ---: | ---: | ---: |
| `native` 执行 | 84.26 ms | 28.93 µs | 28.98 µs |
| `wasm-gc` 执行 | 88.73 ms | 22.81 µs | 22.75 µs |
| `native` 端到端 | 未列出 | 308.84 µs | 312.01 µs |
| `wasm-gc` 端到端 | 未列出 | 276.82 µs | 277.18 µs |

小规模下 O8 的原生执行均值略高于 O7。换到 `scale=50`，原生执行均值从 O7 的 741.05 µs 降至 O8 的 637.45 µs。耗时受环境和查询形态影响。以上为项目自建负载的档位比较，不代表官方 TPC 成绩或相对其他数据库的加速比。

**泛化。** [G01–G30](docs/genbench_baseline.md) 在 `scale=2` 将 O7、O8 的结果与 O0 比较。在 `scale=50`，O7 与 O8 每条查询的输出行数和两种工作量均相同。两档的算子工作量各为 694,353，元组级逻辑工作量各为 810,471。仅 14/30 条生成 `HolisticProgram`，其余查询也计入统计。

## 六、评审复现方式

### 先看计划和结果

在仓库根目录执行 `python3 -m http.server 8080 --bind 127.0.0.1 -d web`，用支持 WasmGC 和 `js-string` 的浏览器打开 [本地工作台](http://127.0.0.1:8080/)。保留 `SF=2`，选 `Q01`，点击 **Run & Compare O0 → O8**。逐档查看计划。按[基准报告](BENCHMARK.md)第 4 节，O7 与 O8 均输出 10 行，`Batch Ops` 为 6，`Logical Work` 为 304。再选 `R10-03` 检查分区窗口排名。

工作台直接加载 [WasmGC 文件](web/sqlopt_engine.wasm)。基准报告第 7 节记录原始大小 596,650 B，`gzip -9` 为 209,928 B。压缩大小受工具实现与文件头影响，核验同一产物可对照报告中的原始文件 SHA-256。

### 从源码复核

使用 `v1.5.0` 的干净源码副本，在根目录执行。仓库记录的环境为 `moon 0.1.20261218`、`moonc v1.0.0-rc3+59b6157b9`、Why3 1.6.0、Z3 4.8.12、Python 3.12.3（SQLite 3.45.1）及 Node.js 22.12.0。`moon info` 会刷新接口文件，先确认没有未保存的接口改动。

```bash
git rev-parse --short HEAD
moon version --all
moonc -v
python3 -c "import sqlite3; print(sqlite3.sqlite_version)"
moon fmt --check
moon info && git diff --exit-code -- '*.mbti'
moon check --deny-warn --target all
moon test --deny-warn --target all
moon build --target all --release
moon prove --deny-warn verified
```

以下命令分别复核外部差分、泛化回归、九档工作量以及两种后端的耗时。默认参数保留仓库已有的差分报告和基准数据。

```bash
moon build cmd/main --target native --release
python3 scripts/sqlite_conformance.py --levels O0,O7,O8
python3 scripts/genbench_gate.py
moon run cmd/main --target native --release
moon bench --target native --release
moon bench --target wasm-gc --release
```

送审打包时，用 `moon package --list` 核对许可证、署名、披露与提案是否随包分发。在独立的 MoonBit 示例项目执行 `moon add XinOrigin/sqlopt`，核实解析版本，按[中文教程](docs/quickstart-zh.md)导入并运行示例。

## 七、局限与后续计划

- **存储与 SQL 范围。** 当前使用内存表，不提供持久化、事务或并发写入。窗口仅支持默认帧，`LIKE` 尚无 `ESCAPE` 子句。递归 CTE 限顶层查询，设有 1,000 次迭代和 100,000 行上限。
- **优化覆盖。** 非聚簇列上的前缀范围重写可能增加谓词求值次数。窗口、部分外连接和集合谓词仍会触发回退。下一步按[路线图](ROADMAP.md)扩展融合与编译范围，并保留回退场景的工作量回归检查。
- **验证与易用性。** 后续优先补充窗口帧和递归终止性质的验证，跟进机器整数超时，扩充差分用例，推进交互式 CLI 与 CSV 支持。以上均为后续计划。
