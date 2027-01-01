# Round 10 跨后端 / 打包审计（`R10-W3-06`，v1.5.0 / 0.15.0）

> 审计分支：`round10/backend-audit`（基于 `round10/integration` @ `c8d59cf`）
> 审计日期：2026-12-24
> 结论：**PASS** — 4 后端编译/测试/构建全绿，新特性在 4 后端行为一致，WasmGC 已由最新 `web_api` 重建并通过 Node 22 冒烟，包内容无泄漏，`moon publish --dry-run` 通过。
> 当前状态说明：本文是发布前审计的历史记录。递归 CTE 已在当前 `main` 实现并由 `A161–A164` 覆盖，真实发布状态和当前工具链验证见 [`round_10_release.md`](round_10_release.md)。

## 1. 环境与工具链

| 工具 | 版本 / 路径 |
| :--- | :--- |
| `moon` | `0.1.20261218 (6ec65ea 2026-12-18)` |
| `moonc` | `v1.0.0-rc3+59b6157b9 (2026-12-22)` |
| `moonrun` | `0.1.20261218 (6ec65ea 2026-12-18)` |
| `moon-wasm-opt` | `$HOME/.moon/bin/moon-wasm-opt` |
| Node.js（WasmGC 冒烟） | `v22.12.0`（`/opt/node22/bin/node --experimental-wasm-imported-strings`） |

## 2. 四后端编译、测试与构建

### 2.1 格式与接口

```bash
moon fmt --check
# Finished. moon: ran 85 tasks, now up to date  (exit 0)

moon info && git diff --exit-code
# moon info 未产生任何 .mbti 变更；提交后工作区干净时 exit 0
```

### 2.2 类型检查（wasm / wasm-gc / js / native）

```bash
moon check --deny-warn --target all
# Finished. moon: ran 100 tasks, now up to date
# Check passed  (exit 0)
```

### 2.3 全量测试（wasm / wasm-gc / js / native）

```bash
moon test --deny-warn --target all
# Total tests: 231, passed: 231, failed: 0. [wasm]
# Total tests: 231, passed: 231, failed: 0. [wasm-gc]
# Total tests: 231, passed: 231, failed: 0. [js]
# Total tests: 231, passed: 231, failed: 0. [native]
```

- 合计 **231 × 4 = 924** 次测试执行全部通过，0 失败、0 跳过、0 警告。
- 根包 Round 10 测试文件共 **151** 个 `test` 声明，全部在 4 后端执行，覆盖：
  - 字符串/UTF-16：`sqlopt_round10_like_test.mbt`（`like_prefix_successor` 0xFFFF 进位、补充平面 emoji、反斜杠字面量）、`sqlopt_round10_audit_fixes_test.mbt`（引号/反斜杠/换行/制表/CR/控制字符/中文/emoji JSON 转义）。
  - 浮点/NaN：`sqlopt_round10_inlist_test.mbt`（FLOAT IN-list、NaN 3VL）、`sqlopt_round10_isnull_test.mbt`（NaN 不是 NULL）、`sqlopt_round10_topk_test.mbt`（NaN 排序、字符串键）、`sqlopt_round10_window_agg_test.mbt`（浮点窗口聚合）、`sqlopt_round10_orderby_test.mbt` / `sqlopt_round10_setops_test.mbt`（浮点排序与集合运算）。
  - 递归/深度：`sqlopt_round10_syntax_test.mbt`（`WITH RECURSIVE` 线性递归/UNION 去重/多列状态/层级遍历、`WITH recursive AS` 兼容、CTE 自引用拒绝）、解析器 128 层深度上限与绑定器 64 层 CTE/视图深度上限。

### 2.4 Release 构建（4 后端）

```bash
moon build --target all --release
# Finished. moon: ran 95 tasks, now up to date
# Artifacts:
#   cmd/main  wasm / wasm-gc / js / native
#   web_api   wasm / wasm-gc / js / native
```

## 3. 跨后端行为一致性（CLI 差分）

使用 `cmd/main --conformance 0 O7 --setup <schema> <queries...>` 在 4 后端执行同一组 **29** 条查询，逐字节比较 JSON 输出：

| 后端 | 输出行数 | 字节数 | 与 native 对比 |
| :--- | ---: | ---: | :---: |
| `native` | 29 | 2384 | 基准 |
| `wasm` | 29 | 2384 | **完全一致** |
| `wasm-gc` | 29 | 2384 | **完全一致** |
| `js` | 29 | 2384 | **完全一致** |

覆盖范围（全部 `ok:true` 或预期错误，JSON 均可解析）：

- **字符串/浮点/JSON**：UTF-8 中文与 emoji、SQL `''` 引号转义、反斜杠、字符串内换行、`-0.0`、`1e10`、浮点聚合 `SUM/AVG/MIN/MAX`、浮点窗口聚合、字符串排序。
- **新 SQL 表面**：`RIGHT JOIN`、`FULL OUTER JOIN`、`NATURAL JOIN`、`CREATE VIEW`、`INSERT ... SELECT`、`ROW_NUMBER/RANK`、`SUM/AVG/COUNT OVER`、`WITH` 列别名、`UNION DISTINCT`、`UNION ALL`。
- **Wave 2 优化器/修复**：IN-list（含重复值）、`LIKE 'a%'` / `NOT LIKE` 3VL、`IS NULL`、Top-K（`LIMIT/OFFSET`、浮点键）、复合 `ORDER BY`、负 `OFFSET`、重复列名、`NOT IN (1, NULL)` 3VL、子查询 `IN`。
- **递归/深度**：`WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5) SELECT x FROM c` 在 4 后端均返回 `1..5`（W3-03 实现）；130 层括号嵌套返回 `ParseError: Expression or query nesting depth exceeded`，4 后端错误文案一致。

> **JS CLI argv 说明（既有行为，非 Round 10 回归）**：MoonBit JS 后端的 `@env.args()` 直接返回 `process.argv`（含 `node` 可执行文件与脚本路径），而 native / wasm / wasm-gc 返回 `[program, ...args]`。因此直接 `moon run cmd/main --target js -- ...` 时 CLI 子命令不会命中；本次差分在 JS 侧通过 `process.argv = [argv0, ...args]` 归一化后执行。该问题不影响库 API、`moon test --target all` 或 WasmGC 浏览器桥；建议后续在 `cmd/main/main.mbt` 增加 `#cfg(target="js")` 参数归一化（本次审计未修改 `cmd/main/main.mbt`，避免超出 W3-06 文件所有权）。

## 4. WasmGC 重建与 Node 22 冒烟

```bash
moon build web_api --target wasm-gc --release
WASM_RAW="_build/wasm-gc/release/build/web_api/web_api.wasm"
"$HOME/.moon/bin/moon-wasm-opt" \
  --enable-gc --enable-reference-types --enable-multivalue \
  --enable-bulk-memory --enable-sign-ext \
  --enable-nontrapping-float-to-int --enable-mutable-globals \
  -Oz --strip-debug --strip-producers \
  "$WASM_RAW" -o web/sqlopt_engine.wasm
```

| 产物 | 大小 | SHA-256 |
| :--- | ---: | :--- |
| `web_api.wasm`（raw release） | `785,413` bytes | `66f86a2240b86e882865ba1d197bd9a07c275c26bb9376a70ce68a843124f671` |
| `web/sqlopt_engine.wasm`（优化后） | **`585,761` bytes（`572.0 KiB`）** | `df2099eae0008353fecd0132bb0ea348d91b7708ffae4078e78988b6388a51e0` |
| `web/sqlopt_engine.wasm` gzip -9 | **`206,106` bytes（`201.3 KiB`）** | — |

Node 22 冒烟（`/opt/node22/bin/node --experimental-wasm-imported-strings`）：

```text
WasmGC Node 22 smoke test PASSED: 572.0 KiB, 12 presets, 9 tiers verified, 19 feature queries verified, view/INSERT SELECT verified.
```

- 5 个导出齐全：`get_presets_json`、`reset_tpch_json`、`get_catalog_stats_json`、`exec_script_json`、`inspect_query_json`。
- 12 presets、9 档（末档 `O8_CompiledPipeline`）、每档 `exact_match === true`。
- 19 条 `featureQueries`（6 条既有 CTE/USING/UNION/INTERSECT/EXCEPT/LIMIT overflow + 13 条 Round 10 新特性：RIGHT/FULL/NATURAL JOIN、窗口函数、IN-list、LIKE prefix、IS NULL、Top-K、WITH 列别名、UNION DISTINCT、负 OFFSET、重复列名、JSON 转义）全部 `exact_match`；视图 + `INSERT ... SELECT` 冒烟通过。
- **契约偏差说明（已解决）**：W3-03 按验证契约 A161–A164 实现了 `WITH RECURSIVE`（线性递归、UNION 去重终止、多列状态、层级遍历、迭代/行数上限）；W4-02 已将 CI Node 22 冒烟改为正向验证递归 CTE 结果（`exec_script_json` 物化后检查 9 档 `exact_match`）。

## 5. 打包审计

### 5.1 `moon package --list` 与 zip 内容

```bash
moon package --list
# Package to .../_build/publish/XinOrigin-sqlopt-0.15.0.zip
```

- 包内文件 **125** 个（含本审计报告）；与 `git ls-files`（132 个）对比，仅排除以下 7 个仓库专用文件：
  - `.githooks/README.md`、`.githooks/pre-commit`
  - `.github/workflows/ci.yml`、`.github/workflows/pages.yml`
  - `.gitignore`、`.moonignore`
  - `AGENTS.md`
- **无泄漏**：zip 中不含 `_build/`、`.github/`、`.githooks/`、`AGENTS.md`、`.git/`、`.mooncakes/`、`.moonagent/`、`.DS_Store`；无未跟踪文件被打包。
- **保留 README 链接文件**：`README.mbt.md`、`README.md`、`README.zh-CN.md`、`docs/audits/*.md`、`docs/genbench_baseline.md`、`docs/quickstart-zh.md`、`scripts/genbench_gate.py`、`scripts/sqlite_conformance.py`、`web/index.html`、`web/sqlopt_engine.wasm` 均在包内。
- `.moonignore` 已覆盖构建/缓存目录（`_build`、`target`、`.mooncakes`、`.moonagent`）、VCS/CI/钩子（`.git`、`.github`、`.githooks`）与内部指令（`AGENTS.md`）；本次审计未发现需要新增的排除项，**未修改 `.moonignore`**。

### 5.2 `moon publish --dry-run`

```bash
moon publish --dry-run
# Running moon check ...
# Check passed
# validating packaged zip: .../_build/publish/XinOrigin-sqlopt-0.15.0.zip
# extracting packaged zip to .../mooncake_publish_check...
# running moon check on extracted package
# Check passed
# Server status: 202 Accepted  (exit 0)
```

- `moon.mod` 版本由 `0.14.0` 调整为 **`0.15.0`**（`0.14.0` 已在 mooncakes 存在，dry-run 会返回 409 duplicate；`0.15.0` 尚未发布，mooncakes API 当前 `versions: ['0.14.0', '0.13.0']`）。
- 仅执行 dry-run，**未执行真实 `moon publish`**，未提交任何凭据。
- `moon.mod` 的 `description` 仍为 v1.4.0 文案（`75/75`、`108/108`），按契约 §6.2 由 W4-05 在发布提交中更新为 Round 10 计数。

## 6. 变更文件与集成提示

| 文件 | 变更 | 说明 |
| :--- | :--- | :--- |
| `moon.mod` | `version = "0.14.0"` → `"0.15.0"`（1 行） | 使 `moon publish --dry-run` 通过；`description` 留给 W4-05 |
| `web/sqlopt_engine.wasm` | 二进制重建（`527,412` → `585,761` bytes） | 由最新 `web_api` + `moon-wasm-opt -Oz` 生成 |
| `docs/audits/round_10_backend_audit.md` | 新增 | 本审计报告 |

- `.moonignore`、`moon.pkg`、`*/pkg.generated.mbti` 均无需改动；`moon info` 无 `.mbti` 差异。
- 未修改任何既有测试、`cmd/main/main.mbt`、`.github/workflows/ci.yml`、`web/index.html` 或 README/CHANGELOG（分别属于 W4-02/W4-03/W4-05）。

## 7. 未完成项 / 后续归属

1. **W4-02（已完成）**：更新 `.github/workflows/ci.yml` 的 Node 22 冒烟 `featureQueries`（`WITH RECURSIVE` 改为正向验证递归 CTE 结果，追加 §4.2 其余新特性与视图/INSERT SELECT 断言）；CI 分支过滤 `round10/**`；conformance `--levels O0,O7,O8`；genbench G01–G30。
2. **W4-03 / W4-05**：更新 `moon.mod` description、README/CHANGELOG/BENCHMARK/CONFORMANCE、`web/index.html` 版本与 Round 10 presets（当前 `get_presets_json` 返回 12 条，与现有 `web/index.html` 一致）。
3. **可选后续**：`cmd/main/main.mbt` 增加 JS 后端 `@env.args()` 归一化，使 `moon run cmd/main --target js -- <args>` 与 native/wasm/wasm-gc 行为一致（不影响本次 4 后端库测试与 WasmGC 冒烟）。
