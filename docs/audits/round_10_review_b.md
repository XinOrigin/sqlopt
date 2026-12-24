# Round 10 交叉审查 B（优化器 / 执行器 / 证明，`R10-W4-01`，v1.5.0 / 0.15.0）

> 审查分支：`round10/review-b`（基于 `round10/integration` @ `8d937f8`）
> 审查日期：2026-12-24
> 结论：**PASS（2 个 blocker 已修复并补测试）** — 优化器/执行器/证明实现与契约一致；递归 CTE `UNION` 跨类型数值去重错误与定理 34 非生产 live-wire 已最小修复；其余为防御性加固、注释修正与非 blocker 记录。

## 1. 环境与工具链

| 工具 | 版本 / 路径 |
| :--- | :--- |
| `moon` | `0.1.20261218 (6ec65ea 2026-12-18)` |
| `moonc` | `v1.0.0-rc3+59b6157b9 (2026-12-22)` |
| Z3 | `/usr/bin/z3` |
| Node.js | `v22.12.0`（`/opt/node22/bin/node`） |
| machine_int prelude | `/root/.moon/lib/prelude_proof_machine_int` |

## 2. 验证结果（修复后）

| 命令 | 结果 |
| :--- | :--- |
| `moon fmt --check` | 通过（exit 0） |
| `moon check --deny-warn --target native` | 通过（exit 0） |
| `moon test --deny-warn --target native` | **244 tests, 244 passed, 0 failed**（原 243 + 新增 1 个递归 CTE 去重测试） |
| `moon prove --deny-warn verified` | **92 goals proved**，0 timeout，0 invalid，`1 of 1 packages proved` |
| `MOON_PROVE_PRELUDE_OVERRIDE=/root/.moon/lib/prelude_proof_machine_int moon prove --deny-warn verified` | **116 goals proved, 9 timeout**（`valid=116, invalid=0, timeout=9`）；9 个 timeout 仍为基线 3 个非线性目标 `and_selectivity_bp` / `containment_join_card` / `semi_join_card_bound`，**无新增 timeout** |
| `moon build cmd/main --target native --release` | 成功 |
| `python3 scripts/genbench_gate.py` | **PASS**：`GENBENCH_EQ:PASS scale=2 queries=30 o0_work=4948107 o7_work=28498 o8_work=28498 o0_logical=2319805 o7_logical=39406 o8_logical=39406`；`O8_CompiledPipeline work == O7 work (694353 / 810471)`；30 条查询逐条 work/logical_work/rows 一致；总 work/logical 与 baseline 一致（+0.0%）；anti-overfit gate passed |
| `python3 scripts/sqlite_conformance.py --levels O0,O7,O8` | **180/180 passed**（TPC-H 12/12，Adversarial 168/168），408.2 ms |
| `python3 scripts/o8_bench.py --self-test` | PASS（24 checks） |
| `moon info && git status --short` | 无 `.mbti` 变更；工作区仅含本次预期改动 |

## 3. 审查范围与检查项

### 3.1 三值逻辑（3VL）与 NULL 语义

| 检查项 | 结论 | 证据 |
| :--- | :--- | :--- |
| RIGHT / FULL OUTER JOIN 的匹配、未匹配行 NULL 填充、`USING` 合并列 | 通过 | `exec/executor.mbt` `PNestedLoopJoin` / `PHashJoin` / `PMergeJoin` 的 `r_matched` / `pad_left_nulls` / `pad_right_nulls`；`plan/holistic_ir.mbt` `build_join_ir` 仅接受 Inner/Left/Semi/Anti，Right/Full 在 `latemat` / `holistic` 禁用快路径并回退 `exec_plan_rows`；binder `USING`/`NATURAL` 的 COALESCE 合并列；conformance A97–A109 全通过 |
| `NOT IN` / `NOT LIKE` 的 UNKNOWN 传播 | 通过 | `exec/eval.mbt` 通用 3VL 与 `PUnary(Not, Like)`；`exec/round10_inlist.mbt` `in_set_pass` + `in_list_3vl_result`；`exec/eval.mbt` `like_not_prefix_3vl`；conformance A01–A05、A136、A141、A145 全通过 |
| 窗口函数 NULL 排序与 peers 帧 | 通过（NaN 边界见 §5） | `exec/executor.mbt` `PWindow` 分区/排序/ROW_NUMBER/RANK/累计 SUM/AVG/COUNT 帧；`exec/latemat.mbt` PWindow 回退 `exec_plan_rows`；conformance A118–A135 全通过 |
| IS NULL / IS NOT NULL 3VL 与位图探测 | 通过 | `exec/round10_isnull.mbt` `null_word_bits` / `word_mask` / `null_probe_synopsis` / `collect_null_rows`；`exec/latemat.mbt` 单谓词与多谓词路径；`exec/holistic.mbt` `check_bound_pred_synopsis` / `fill_blk_sel` / `eval_bound_preds_row`；conformance A144–A147 全通过 |
| IN-list 3VL、NaN、跨类型数值、字典位图 | 通过（防御性加固见 §4.3） | `plan/holistic_ir.mbt` `PInSet` 阈值 8；`exec/round10_inlist.mbt` `InSetInt` / `InSetIntHash` / `InSetFloat` / `InSetStr` / `InSetBool`；`exec/columnar.mbt` `FastColPred::InSet`；`exec/latemat.mbt` `in_set_scan_direct` / `in_set_word_mask`；`exec/holistic.mbt` `BPInSet`；`exec/holistic_o8.mbt:170` `BPInSet(..) => None` 回退 O7；conformance A136–A139 全通过 |
| LIKE prefix range 与 `%`/`_`/转义/UTF-16 边界 | 通过 | `optimizer/round10_like.mbt` 纯前缀提取、UTF-16 code unit 后继、`0xFFFF` 无上界、And/Or 递归但不进 Not；`rewrite_logical` / `rewrite_and_pushdown_fast` 在 fold 后 pushdown 前调用；`plan/expr.mbt` `match_like` 优先 `%`；`exec/holistic.mbt` / `holistic_o8.mbt` `like_prefix_range_check` 调用点 `threshold_did` 由 `bind_pred_ir` 保证在 `(0, dlen)`；conformance A140–A143 全通过 |
| 集合运算 NULL 等价与去重 | 通过 | `exec/executor.mbt:208` `group_keys_equiv` 使用 `@types.exact_key_equiv`（NULL 等于 NULL、Int/Float 数值等价、`-0.0` 等于 `+0.0`）；`combine_set_op_rows` / `execute_set_op_chain` 统一使用 `set_op_insert_if_new` / `set_op_seen_contains`；conformance A60–A72、A159 全通过 |

### 3.2 溢出与边界

| 检查项 | 结论 | 证据 |
| :--- | :--- | :--- |
| Top-K capacity 与 LIMIT/OFFSET 溢出 | 通过 | `exec/round10_topk.mbt` `topk_heap_capacity` / `topk_slice_bounds_safe`（`@verified` 定理 36/37/38）；`exec/executor.mbt` `PLimit` 与 `sort_limit_set_op_rows` 负 offset 修复；conformance A74–A76、A148–A151、A165–A166 全通过；`sqlopt_round10_topk_test.mbt` / `sqlopt_round10_setops_test.mbt` 覆盖 `INT32_MAX` 与负 offset |
| 递归 CTE 迭代/行数上限 | 通过 | `sqlopt.mbt` `materialize_recursive_ctes`：`iter > 1000` 报 `ExecError: Recursive CTE iteration limit exceeded: <name>`；`all_rows.length() > 100000` 报 `ExecError: Recursive CTE row limit exceeded: <name>`；`sqlopt_round10_syntax_test.mbt` 显式断言两条错误文案 |
| 解析器/绑定器深度上限 | 通过 | 解析器 128 层、绑定器 64 层 CTE/视图深度上限；`sqlopt_round10_syntax_test.mbt` 与 `round_10_backend_audit.md` 记录；130 层括号返回 `ParseError: Expression or query nesting depth exceeded` |
| 理论溢出边界（非 blocker） | 记录 | `exec/columnar.mbt` `next_pow2_cap` 对 >2^29 字面量会溢出/死循环；`topk_heap_child_index` 要求 `heap_len <= 1073741823`，`topk_heap_select` 在 n > 2^30-1 时可能违反前置条件；见 §5 |

### 3.3 O8 回退与等价性

| 检查项 | 结论 | 证据 |
| :--- | :--- | :--- |
| O8 对新特性的回退 | 通过 | `exec/holistic_o8.mbt:170` `BPInSet(..) => None`；Right/Full join、PWindow 在 `latemat` / `holistic` 回退 `exec_plan_rows`；`exec/holistic_o8.mbt` tag 7/8 处理 IS NULL/LIKE prefix；O8 不报错、不返回错误结果 |
| O0 / O7 / O8 结果一致 | 通过 | conformance 180/180（O0,O7,O8）；genbench gate 30 条查询 O8 逐查询 work/logical_work/rows 与 O7 一致；`sqlopt_round10_syntax_test.mbt` 的 `r10_sx_assert_equiv_all` 对 O0..O8 全档位逐位等价断言 |
| O8 编译管线 work 与 O7 一致 | 通过 | `O8_CompiledPipeline work == O7 work (694353 / 810471)`；`GENBENCH_EQ` 的 O8 字段校验通过 |

### 3.4 错误信息与 EXPLAIN

| 检查项 | 结论 | 证据 |
| :--- | :--- | :--- |
| 递归 CTE 错误文案 | 通过 | 非递归 CTE 自引用 `BindError: Circular CTE reference: c`；`WITH recursive(x)` 保留 `ParseError: Recursive CTEs are not supported`；列数不匹配 `BindError: table c has 1 values for 2 columns`；终止项列数不匹配 `BindError: SELECTs to the left and right of UNION ALL do not have the same number of result columns`；迭代/行数上限文案见 §3.2 |
| 重复列名错误文案 | 通过（契约文案偏差见 §5） | `types/types.mbt` `Catalog::create_table` 返回 `BindError: duplicate column name: <name>`；与 SQLite 文案及现有 Round 10 测试一致 |
| 负 OFFSET / 负 LIMIT | 通过（契约语义偏差见 §5） | 负 OFFSET 归一为 0；负 LIMIT 在 binder 归一为 `None`（SQLite 语义，无上限）；直接 API `PLimit(limit=Some(-1))` / `sort_limit_set_op_rows(limit=Some(-1))` 经 `topk_slice_bounds_safe` 返回 0 行；conformance A165/A166 与 `sqlopt_round10_audit_fixes_test.mbt` 覆盖 |
| EXPLAIN / EXPLAIN ANALYZE 标注 | 通过 | `sqlopt.mbt` `explain_select_with_stats` 递归 CTE 分支先物化再解释主查询，`--- Logical Plan ---` / `--- Physical Plan ---` / `--- Execution Stats ---` 与 `output_rows=` 正确；集合运算 `--- Set Operation Plan ---` 单次执行；`sqlopt_round10_syntax_test.mbt` 断言 `Optimization Level: O7_HolisticFusion`、`--- Logical Plan ---`、`--- Execution Stats ---`、`output_rows=5` |
| 集合运算链与 EXPLAIN ANALYZE 单次执行 | 通过 | `exec/executor.mbt:1584` `execute_set_op_chain` 左结合、连续 `UnionAll` 预分配、连续 `Union` 复用 `seen`、`Intersect`/`Except` 复用 `right_set`/`emitted`；`sqlopt.mbt` `execute_select_stmt` 与 `explain_select_with_stats` 单次执行；`web_api/bridge.mbt` 使用 chain；`sqlopt_round10_setops_test.mbt` 覆盖 EXPLAIN ANALYZE stats 与直接查询相等 |

### 3.5 证明（定理 28–44）与 live-wire

| 检查项 | 结论 | 证据 |
| :--- | :--- | :--- |
| 定理 28–44 全部存在且语义与契约 §2 一致 | 通过 | `verified/invariants.mbt` 28–44；`verified/specs.mbtp` 新增 `in_list_find_post`、`like_prefix_range_ok`；`sqlopt_round10_proofconf_test.mbt` 对 17 个新定理做运行时交叉验证 |
| 每个新定理至少被一个生产代码路径调用 | 通过（定理 34 已修复） | 见下表；`grep -rn '@verified\.' --include='*.mbt'` 核对，17 个定理均有非测试调用点 |
| 默认 prelude 全部证毕、0 超时 | 通过 | `moon prove --deny-warn verified`：92 goals proved，0 timeout |
| machine_int 审计不新增超时 | 通过 | 116 proved / 9 timeout；9 个 timeout 均为基线非线性目标 `and_selectivity_bp`、`containment_join_card`、`semi_join_card_bound` |
| 定理 34 `is_null_probe_complement` live-wire | **修复后通过** | 修复前仅 `exec/round10_isnull.mbt` `col_null_count` 调用，而 `col_null_count` 仅被测试调用；修复后 `exec/latemat.mbt:1391`（生产 IS NOT NULL 快路径）与 `exec/round10_isnull.mbt:173`（`collect_null_rows`，由 `exec/latemat.mbt:1410` 生产路径调用）均调用 |

17 个新定理的生产调用点（修复后）：

| # | 定理 | 生产调用点 |
| :--- | :--- | :--- |
| 28 | `in_list_find_verified` | `exec/round10_inlist.mbt:214` |
| 29 | `in_list_hash_probe_slot` | `exec/round10_inlist.mbt:116,246` |
| 30 | `in_list_3vl_result` | `exec/round10_inlist.mbt:80` |
| 31 | `like_prefix_successor` | `optimizer/round10_like.mbt:68` |
| 32 | `like_prefix_range_check` | `exec/holistic.mbt:596,598,787` 等 7 处 |
| 33 | `like_not_prefix_3vl` | `exec/eval.mbt:56` |
| 34 | `is_null_probe_complement` | `exec/latemat.mbt:1391`、`exec/round10_isnull.mbt:173,231` |
| 35 | `is_null_probe_3vl` | `exec/round10_isnull.mbt:110` |
| 36 | `topk_heap_capacity` | `exec/round10_topk.mbt:18,197,252` |
| 37 | `topk_heap_next_len` | `exec/round10_topk.mbt:78` |
| 38 | `topk_heap_child_index` | `exec/round10_topk.mbt:58,89` |
| 39 | `set_op_union_all_len` | `exec/round10_setop.mbt:15` |
| 40 | `set_op_merge_remaining` | `exec/round10_setop.mbt:35` |
| 41 | `window_partition_len` | `exec/executor.mbt:1311` |
| 42 | `window_frame_end` | `exec/executor.mbt:1398,1420` |
| 43 | `window_rank_advance` | `exec/round10_window.mbt:11` |
| 44 | `window_row_number_next` | `exec/executor.mbt:1317,1390` |

### 3.6 测试覆盖、格式与接口

| 检查项 | 结论 | 证据 |
| :--- | :--- | :--- |
| 不弱化旧测试 | 通过 | 未修改任何既有测试断言；仅新增 1 个测试 |
| 新增测试覆盖修复 | 通过 | `sqlopt_round10_syntax_test.mbt` 新增 `Round 10: WITH RECURSIVE UNION dedup uses SQL key equivalence`，覆盖 Int/Float 跨类型、多列、`-0.0`/`+0.0`、NULL、不同值保留，并对 O0..O8 全档位等价断言 |
| `.mbti` 刷新 | 通过 | `moon info` 无 `.mbti` 差异（仅新增/删除私有函数，无公开签名变化） |
| 格式 | 通过 | `moon fmt --check` exit 0 |
| 无未使用代码/调试输出 | 通过 | 删除不再使用的 `rec_value_key` / `rec_row_key`；无新增调试输出 |

## 4. 发现的问题与修复

### 4.1 Blocker 1：递归 CTE `UNION` 去重使用字符串键，跨类型数值重复行

- **位置**：`sqlopt.mbt` `materialize_recursive_ctes`（原 `rec_row_key` / `rec_value_key`，`Map[String, Bool]`）。
- **问题**：`rec_value_key` 对 `Int(1)` 生成 `"I1"`、对 `Float(1.0)` 生成 `"F1"`（或 `"F1.0"`），不满足 SQL 集合运算的键等价（`Int(1)` 与 `Float(1.0)` 应相等），导致递归项产生的数值等价行被当作新行，既可能输出重复行，也可能多迭代一轮。
- **复现（修复前）**：
  - `WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT x * 1.0 FROM c) SELECT x FROM c`
    - sqlopt：`{"ok":true,"columns":["x"],"rows":[[1.0],[1.0]]}`
    - SQLite：`[(1,)]`
  - `WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT 1.0 FROM c) SELECT x FROM c`
    - sqlopt：`[[1.0],[1.0]]`；SQLite：`[(1,)]`
- **修复**：用哈希桶 `Map[UInt32, Array[Array[@types.Value]]]` + `rec_row_hash`（`@types.value_hash` / `@types.hash_combine_u32`）+ `rec_row_equiv`（`@types.exact_key_equiv`）替换字符串键，与 `exec/executor.mbt` 的 `group_keys_equiv` 集合运算去重语义一致；删除 `rec_value_key` / `rec_row_key`。
- **修复后验证**：
  - `WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT x * 1.0 FROM c) SELECT x FROM c` → `[[1]]`
  - `WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT 1.0 FROM c) SELECT x FROM c` → `[[1]]`
  - `WITH RECURSIVE c(a, b) AS (SELECT 1, 2 UNION SELECT a * 1.0, b + 0.0 FROM c) SELECT a, b FROM c` → `[[1,2]]`
  - `WITH RECURSIVE c(x) AS (SELECT -0.0 UNION SELECT 0.0 FROM c) SELECT x FROM c` → `[[0.0]]`（1 行）
  - `WITH RECURSIVE c(x) AS (SELECT NULL UNION SELECT NULL FROM c) SELECT x FROM c` → `[[null]]`（1 行）
  - `WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT 2 FROM c) SELECT x FROM c ORDER BY x` → `[[1],[2]]`
  - 新增测试通过；O0..O8 全档位等价。

### 4.2 Blocker 2：定理 34 `is_null_probe_complement` 仅由测试路径调用

- **位置**：`exec/round10_isnull.mbt` `col_null_count`（原唯一调用点）；`verified/invariants.mbt:878` 定理 34。
- **问题**：契约 §2.5 第 4 条要求每个新定理至少被一个生产代码路径调用。修复前 `@verified.is_null_probe_complement` 仅出现在 `col_null_count` 中，而 `col_null_count` 只被 `sqlopt_round10_isnull_test.mbt` 调用，生产路径未使用。
- **修复**：
  - `exec/round10_isnull.mbt` `collect_null_rows` 的 `!has_nulls && !want_null` 分支用 `@verified.is_null_probe_complement(0, span)` 计算匹配行数（= `span`）；`collect_null_rows` 由 `exec/latemat.mbt:1410` 生产路径调用。
  - `exec/latemat.mbt` 的 `ColIsNotNull` 且 `!has_nulls` 快路径（生产 IS NOT NULL 扫描）用 `@verified.is_null_probe_complement(0, span)` 计算 `matched`，用于返回 `len` 与选择数组长度。
- **修复后验证**：`grep -rn '@verified.is_null_probe_complement' --include='*.mbt' .` 显示生产调用点 `exec/latemat.mbt:1391`、`exec/round10_isnull.mbt:173`、`exec/round10_isnull.mbt:231`；`moon prove` 仍 92 goals proved；`sqlopt_round10_isnull_test.mbt` 与 conformance A144–A147 通过。

### 4.3 防御性修复：`in_set_pass_row` 未处理空 validity 位图

- **位置**：`exec/round10_inlist.mbt:219` `in_set_pass_row` 的 5 个类型分支。
- **问题**：分支使用 `has_nulls && !@types.bitmap_is_valid(valid, r)`；`bitmap_is_valid` 直接索引 `valid[row_idx >> 6]`，当 `valid.length() == 0` 且 `has_nulls == true`（全 NULL 列的合成 `ColVec`）时会越界 panic。`ColVec::is_valid` 与 `types/columnar_store.mbt` 的 `get_value` 均处理了该分支，契约 §4.3 第 2 条要求防御分支不能漏。
- **修复**：5 个分支统一改为 `has_nulls && (valid.length() == 0 || !@types.bitmap_is_valid(valid, r))`。
- **说明**：正常 `Table` 列存对 `nrows > 0` 总会分配 `valid`（`valid_word_count(nrows) >= 1`），因此该分支主要防御合成/未来列存；现有 IN-list 测试与 conformance A136–A139 通过。

### 4.4 注释修正：`verified/invariants.mbt` 头部证明计数过期

- **位置**：`verified/invariants.mbt:4-7`。
- **问题**：头部注释写 `86/86 goals`、`110/119 goals are proved`，实际为默认 `92/92`、machine_int `116/125`（9 timeout）。
- **修复**：更新为 `92/92 goals` 与 `116/125 goals are proved`。

## 5. 非 blocker 记录 / 契约偏差

以下问题不影响本轮验收，未修改实现或既有测试，记录供 W4-02 / W4-03 / 后续版本处理：

1. **重复列名错误文案与契约 §7.2 不一致**：契约写 `"Duplicate column name: " + cname`（大写 D、列名小写规范化）；实现 `types/types.mbt` `Catalog::create_table` 返回 `"duplicate column name: " + col.name`（小写 d、保留原始大小写）。现有 Round 10 测试断言 `"BindError: duplicate column name: a"` / `"BindError: duplicate column name: A"`，且与 SQLite 文案一致；建议保留实现与测试，仅更新契约文案。
2. **负 LIMIT 语义与契约 §5.3 第 5 条不一致**：契约写 `limit < 0` 按 0 行处理；实际 `plan/binder.mbt` `normalize_limit` 将负 LIMIT 归一为 `None`（无上限，SQLite 语义），conformance A166 与 `sqlopt_round10_audit_fixes_test.mbt` 均按 SQLite 语义断言；直接 API `PLimit(limit=Some(-1))` / `sort_limit_set_op_rows(limit=Some(-1))` 仍经 `topk_slice_bounds_safe` 返回 0 行。建议更新契约文本。
3. **`docs/audits/round_10_backend_audit.md` 过期**：该文档第 51/79/111 行称 `WITH RECURSIVE c(x) AS (...)` 返回 `ParseError: Recursive CTEs are not supported`，但当前实现已支持递归 CTE（`sql/parser.mbt:467-475` 仅拒绝 `WITH recursive(x)` 无 CTE 名形式；conformance A161–A164 通过）。W4-02 更新 CI 冒烟与 W4-03 更新文档时应同步修正。
4. **集合运算去重等价与契约 §6.3 第 1 条文字差异**：契约写 `group_keys_equiv` 使用 `value_equiv`（NaN 等于 NaN）；实际 `exec/executor.mbt:208` `group_keys_equiv` 使用 `@types.exact_key_equiv`（`sql_eq == True`，NaN 不等于 NaN）。`value_equiv` 的 `1e-9` 容差也不适合作为集合去重等价；当前实现与 `value_hash` 1-to-1 配对，且 NaN 在 SQL 层基本不可达（`0.0/0.0` 报 `ExecError: Division by zero`，浮点溢出返回 NULL）。建议更新契约文字为 `exact_key_equiv`。
5. **窗口 peers 的 NaN 判定不一致**：`exec/executor.mbt` `PWindow` 的 `Rank` / 累计帧 peers 判定使用 `group_keys_equiv`（`exact_key_equiv`，NaN != NaN），而排序比较 `value_order_cmp` 视 NaN 相等；O0..O8 走同一路径所以内部一致，SQLite 将 NaN 存为 NULL，conformance 不覆盖。非 blocker，记录。
6. **理论溢出边界**：`exec/columnar.mbt` `next_pow2_cap` 对 >2^29 字面量会溢出/死循环；`topk_heap_child_index` 要求 `heap_len <= 1073741823`，`topk_heap_select` 在 n > 2^30-1 时可能违反前置条件。当前 SQL 表面与测试不触及该量级，记录。
7. **性能观察**：`exec/round10_inlist.mbt` `in_list_eval_int_literals` 在 `eval_pexpr` 每行分配 `FixedArray`；非 blocker，后续可缓存。
8. **混合类型 CTE 物化归一化**：`WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT 2.5 FROM c) SELECT x FROM c` 输出 `[[1.0],[2.5]]`（列类型推断为 TFloat 后归一化），SQLite 输出 `[(1,), (2.5,)]`；与非递归 CTE 物化行为一致（`WITH c(x) AS (SELECT 1 UNION SELECT 2.5) SELECT x FROM c` 同样输出 `1.0`），数值等价，conformance 通过。记录。

## 6. 变更文件清单

| 文件 | 变更 | 说明 |
| :--- | :--- | :--- |
| `sqlopt.mbt` | 递归 CTE `UNION` 去重改为哈希桶 + `value_hash`/`hash_combine_u32`/`exact_key_equiv`；删除 `rec_value_key`/`rec_row_key` | Blocker 1 修复 |
| `sqlopt_round10_syntax_test.mbt` | 新增 `Round 10: WITH RECURSIVE UNION dedup uses SQL key equivalence` 测试 | Blocker 1 回归测试 |
| `exec/round10_isnull.mbt` | `collect_null_rows` 的 `!has_nulls && !want_null` 分支调用 `@verified.is_null_probe_complement(0, span)` | Blocker 2 live-wire |
| `exec/latemat.mbt` | IS NOT NULL `!has_nulls` 快路径调用 `@verified.is_null_probe_complement(0, span)` 计算 `matched` | Blocker 2 live-wire |
| `exec/round10_inlist.mbt` | `in_set_pass_row` 5 个分支增加 `valid.length() == 0` 防御 | 防御性加固 |
| `verified/invariants.mbt` | 头部注释更新为 `92/92`、`116/125` | 注释修正 |
| `docs/audits/round_10_review_b.md` | 新增 | 本审查报告 |

未修改任何既有测试、`.mbti`、`moon.mod`、CI 配置、README/CHANGELOG 或 `web/sqlopt_engine.wasm`。

## 7. 未完成项 / 后续归属

1. **W4-02**：更新 `.github/workflows/ci.yml` 的 Node 22 冒烟 `featureQueries`（当前 `round_10_backend_audit.md` 仍按拒绝 `WITH RECURSIVE` 描述，需改为递归 CTE 正向断言）；CI 分支过滤 `round10/**`；conformance `--levels O0,O7,O8`；genbench G01–G30。
2. **W4-03 / W4-05**：更新 `moon.mod` description、README/CHANGELOG/BENCHMARK/CONFORMANCE、`web/index.html` 版本与 Round 10 presets；同步修正 `round_10_backend_audit.md` 中过期的 `WITH RECURSIVE` 拒绝描述与契约 §5.3/§6.3/§7.2 的文字偏差。
3. **后续可选**：处理 §5 中的理论溢出边界、窗口 NaN peers 一致性、`in_list_eval_int_literals` 每行分配等非 blocker 观察项。
