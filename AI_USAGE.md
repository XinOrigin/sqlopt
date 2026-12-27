# sqlopt 的 AI 使用披露

适用范围为 [sqlopt](https://github.com/XinOrigin/sqlopt) 的 `v1.5.0` 基线（`e691dfc`，模块版本 `0.15.0`）及本次十二月黑客松申报文档。

## 使用范围与可核实记录

项目在研发中使用了 AI 编程助手。Round 10 的 Git 历史中，以下提交带有 `capy-ai[bot]` 共同作者标记。可用 `git log --oneline --fixed-strings --grep='Co-authored-by: capy-ai[bot]' v1.4.0..v1.5.0` 定位变更。

| 环节 | 代表性变更 |
| --- | --- |
| SQL 功能与执行器 | `4a68bef` 实现 `FULL OUTER JOIN`，`d45d26b` 引入有界 Top-K 堆 |
| 测试与形式化验证 | `2983ced` 扩展 SQLite 差分用例，`310e1da` 增加重写规则相关证明 |
| 审查与修复 | `73121e3` 检查 SQL 语义，`db0dc6f` 检查优化器、执行器与证明调用点 |
| 文档与基准 | `941d87d` 更新使用说明，`8d72bb6` 更新基准报告与 WasmGC 产物 |

共同作者标记能定位涉及 AI 的提交，无法据此确定逐行作者、生成比例或每次使用的底层模型。本次使用 OpenAI Codex 辅助核对仓库证据、起草 [NOTICE](NOTICE)、本披露与[项目提案](PROJECT_PROPOSAL.md)，并检查文档链接和示例。引擎运行查询时无需调用 AI 服务。

## 如何验证候选改动

先写清 SQL 预期结果、重写前提和回退条件，再按改动范围检查实现与测试。以下结果来自仓库的[发布核对单](docs/release-0.15.0-checklist.md)、[一致性报告](CONFORMANCE.md)及[基准报告](BENCHMARK.md)。复现环境与完整命令见[项目提案](PROJECT_PROPOSAL.md)。

1. **编译和测试。** `moon check --deny-warn --target all` 与 `moon test --deny-warn --target all` 覆盖 `wasm`、`wasm-gc`、`js`、`native`。每个后端通过 248/248 项，共 992/992 次执行。测试包括 README 可运行示例、边界断言和以 O0 为参照的随机 SQL 差分。
2. **外部差分。** 两个优化档可能共享同一个解析或绑定错误。构建原生 CLI 后，用 `python3 scripts/sqlite_conformance.py --levels O0,O7,O8` 将三个档位分别与 SQLite 3.45.1 比较。报告中 12 条分析查询和 168 条对抗用例共 180/180 通过。无顶层 `ORDER BY` 时保留重复行按多重集比较，浮点数采用报告规定的容差。
3. **形式化验证。** 用 `moon prove --deny-warn verified` 经 Why3 和 Z3 检验[实现](verified/invariants.mbt)与[规格](verified/specs.mbtp)。默认无界整数模型下，44 个定理函数产生的 92/92 个目标已证。单独启用 `prelude_proof_machine_int` 后，116/125 个目标已证，另有 9 个非线性算术目标超时，仍待解决。证明范围限于各函数的契约。
4. **性能回归。** `python3 scripts/genbench_gate.py` 用 `G01–G30` 检查结果等价性和工作量回归。评估优化时保留回退查询，分开报告工作量与实测耗时。不得为接受候选改动而放宽断言或无说明地更新基线。

## 人工审阅与责任

[SQL 审查记录](docs/audits/round_10_review_a.md)与[优化器审查记录](docs/audits/round_10_review_b.md)列出了发现、修复及回归测试。例如，递归 `UNION` 的跨数值类型去重错误有[专门的回归用例](sqlopt_round10_review_a_test.mbt)。这些记录可供复核，无法单独证明每项变更均经人工签核。

提交或发布前，维护者负责人工审阅差异、决定是否采纳，并对交付内容负责。审阅时应独立推导含 `NULL`、重复行和空输入的预期结果，核对证明前提是否在调用处成立，复查异常路径与失败日志，并确认代码来源、许可证和引用。发现差异时保留最小复现，补回归测试后重跑相关检查。

向 AI 提供上下文时只使用必要的公开源码、合成数据和脱敏后的诊断信息。排除访问凭据、私人数据、非公开配置及未授权的第三方材料。发布前由项目负责人确认本披露与实际使用范围一致。
