# Round 10 CI 门禁与集成准备审计（`R10-W4-02`，v1.5.0 / 0.15.0）

> 分支：`round10/ci-integration`（基于 `round10/integration` @ `8d937f8`）
> 日期：2026-12-24
> 结论：**PASS** — CI 门禁已按验证契约 §4 更新；本地模拟的 YAML 解析、格式/类型检查、4 后端测试、native/wasm-gc 构建、Node 22 WasmGC 冒烟、conformance `O0,O7,O8` 与 genbench G01–G30 gate 全部通过。

## 1. 范围与工具链

| 工具 | 版本 / 路径 |
| :--- | :--- |
| `moon` | `0.1.20261218 (6ec65ea 2026-12-18)` |
| `moonc` | `v1.0.0-rc3+59b6157b9 (2026-12-22)` |
| Node.js（WasmGC 冒烟） | `v22.12.0`（`/opt/node22/bin/node --experimental-wasm-imported-strings`） |
| Python | `3.12.3`（stdlib `sqlite3`，SQLite `3.45.1`） |
| `moon-wasm-opt` | `$HOME/.moon/bin/moon-wasm-opt` |

本任务只修改 workflow 文件与本审计报告，未修改任何 MoonBit 源码、测试、脚本或二进制产物。

## 2. 改动清单

### 2.1 `.github/workflows/ci.yml`

1. **`pull_request` 分支过滤**：`[main, 'round9/**']` → `[main, 'round10/**']`。
2. **Node 22 WasmGC 冒烟（`conformance-and-wasmgc`）**：
   - 保留原有 6 条 `featureQueries`（CTE / USING / UNION / INTERSECT / EXCEPT / LIMIT overflow）。
   - 追加 13 条 Round 10 新特性查询：RIGHT JOIN、FULL OUTER JOIN、窗口 `ROW_NUMBER`、窗口 `SUM OVER`、IN-list hash set、LIKE prefix range、IS NULL probe、Top-K heap、NATURAL JOIN + WITH 列别名、UNION DISTINCT、负 OFFSET、重复列名、CLI JSON 转义。`featureQueries` 共 **19** 条，逐条断言 `ok === true`、`levels.length >= 9`、每档 `exact_match === true`。
   - **WITH RECURSIVE**：`inspect_query_json` 直接走绑定/优化路径，不物化递归 CTE（直接查询返回 `BindError: Circular CTE reference: cnt`）。因此冒烟通过 `exec_script_json` 执行 `CREATE TABLE ci_rec (x INT NOT NULL); INSERT INTO ci_rec WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 5) SELECT x FROM cnt;`，再对 `ci_rec` 执行 `inspect_query_json("SELECT x FROM ci_rec ORDER BY x ASC")`，断言 9 档 `exact_match === true` 且结果行严格等于 `[[1],[2],[3],[4],[5]]`。这验证了递归 CTE 的实际结果，而不是断言拒绝。
   - **视图 / INSERT ... SELECT**：按 §4.2 追加 `ci_v` / `ci_v_hi` 脚本（建表、插入、建视图、`INSERT INTO ci_v SELECT 3, 30`），对视图执行 `inspect_query_json`，断言 9 档 `exact_match === true` 且结果行严格等于 `[[2,20],[3,30]]`。
   - `presets.length >= 12` 保持不变（当前 `get_presets_json` 返回 12 条；若 W4-03 新增 Round 10 presets，需同步调整下限）。
   - 冒烟日志追加 `recursive CTE + view/INSERT SELECT verified`。
3. **Conformance 步骤**：`python3 scripts/sqlite_conformance.py` → `python3 scripts/sqlite_conformance.py --levels O0,O7,O8`。
4. **Genbench 步骤名**：`Anti-overfit generalized workload gate (G01–G20)` → `Anti-overfit generalized workload gate (G01–G30)`；命令保持 `python3 scripts/genbench_gate.py`（脚本已校验 `queries=30`、`GENBENCH_EQ` 的 O8 work/logical 相等，以及 O8 逐查询 `work`/`logical_work`/`rows` 与 O7 一致）。
5. `formal-verification` 保持 `moon prove --deny-warn verified`（自动覆盖新定理）；`check-test-build` 保持 `moon info && git diff --exit-code` 与 4 后端 check/test/build，新测试文件自动执行。

### 2.2 `.github/workflows/pages.yml`

按 §4.5 复核：路径触发已包含 `web/**`、`web_api/**`、`sql/**`、`plan/**`、`optimizer/**`、`exec/**`、`types/**`、`stats/**`、`bench_suite/**`、`moon.mod`、`.github/workflows/pages.yml`；部署步骤从最新 `web_api` 重新构建 wasm-gc 并优化为 `web/sqlopt_engine.wasm`。发布提交触及 `web/index.html` 或 `moon.mod` 即触发 Pages 重建，**无需新增路径，本文件未改动**。

## 3. 本地验证

### 3.1 YAML 语法解析

```bash
python3 - <<'PY'
import yaml, pathlib
for p in [".github/workflows/ci.yml", ".github/workflows/pages.yml"]:
    data = yaml.safe_load(pathlib.Path(p).read_text())
    print(p, "parsed OK; top keys:", list(data.keys()))
PY
```

结果：两个 workflow 均解析成功；`ci.yml` 触发为 `push: [main]`、`pull_request: [main, round10/**]`、`workflow_dispatch`，jobs 为 `check-test-build`、`formal-verification`、`conformance-and-wasmgc`；`pages.yml` 触发路径与 jobs 结构正常。

### 3.2 格式、类型检查与测试

```bash
moon fmt --check
moon check --deny-warn --target native
moon test --deny-warn --target native
# Total tests: 243, passed: 243, failed: 0.
```

补充全后端验证：

```bash
moon check --deny-warn --target all
moon test --deny-warn --target all
# Total tests: 243, passed: 243, failed: 0. [wasm]
# Total tests: 243, passed: 243, failed: 0. [wasm-gc]
# Total tests: 243, passed: 243, failed: 0. [js]
# Total tests: 243, passed: 243, failed: 0. [native]
```

### 3.3 构建与 Node 22 WasmGC 冒烟

```bash
moon build cmd/main --target native --release
moon build web_api --target wasm-gc --release
"$HOME/.moon/bin/moon-wasm-opt" \
  --enable-gc --enable-reference-types --enable-multivalue \
  --enable-bulk-memory --enable-sign-ext \
  --enable-nontrapping-float-to-int --enable-mutable-globals \
  -Oz --strip-debug --strip-producers \
  _build/wasm-gc/release/build/web_api/web_api.wasm \
  -o /tmp/r10-ci-smoke/sqlopt_engine.wasm
```

- 从 `.github/workflows/ci.yml` 原样提取 Node 冒烟脚本（仅将 wasm 路径替换为本次新构建的 `/tmp/r10-ci-smoke/sqlopt_engine.wasm`），以 `/opt/node22/bin/node --experimental-wasm-imported-strings` 执行：

```text
WasmGC Node 22 smoke test PASSED: 581.6 KiB, 12 presets, 9 tiers verified, 19 feature queries verified, recursive CTE + view/INSERT SELECT verified.
```

- 新构建产物：`web_api.wasm` raw release `797,971` bytes（SHA-256 `24d49079…`）；`moon-wasm-opt -Oz` 后 `595,565` bytes（`581.6 KiB`，SHA-256 `1648010e…`）。
- 5 个导出、12 presets、9 档（末档 `O8_CompiledPipeline`）、19 条 featureQueries、递归 CTE 结果与视图/INSERT SELECT 均通过。

### 3.4 Conformance（`O0,O7,O8`）

```bash
python3 scripts/sqlite_conformance.py --levels O0,O7,O8
# Conformance Summary (SQLite 3.45.1 vs sqlopt O0,O7,O8 at scale=2):
# 180/180 passed (TPC-H: 12/12, Adversarial: 168/168) in 457.5 ms.
```

A161–A164（WITH RECURSIVE）、A165–A168（负 OFFSET/负 LIMIT/重复列名/CLI JSON 转义）等全部 PASS。

### 3.5 Genbench gate（G01–G30 + O8 逐查询）

```bash
python3 scripts/genbench_gate.py
# [PASS] GENBENCH_EQ:PASS scale=2 queries=30 o0_work=4948107 o7_work=28498 o8_work=28498 o0_logical=2319805 o7_logical=39406 o8_logical=39406
# [PASS] O8_CompiledPipeline work == O7 work (694353 / 810471); per-query work/logical_work/rows match on 30 queries
# Total Work: 694353 -> 694353 (+0.0%)
# Logical Work: 810471 -> 810471 (+0.0%)
# HolisticProgram coverage: 14/30 -> 14/30
# [PASS] anti-overfit gate passed (equivalence + deterministic work/logical within tolerance)
```

## 4. 发现的问题与说明

1. **`inspect_query_json` 不支持递归 CTE 直接检查（非回归）**：`web_api/bridge.mbt` 的 `inspect_query_json` 直接调用 `parse_select_sql` + `bind_select` + `optimize_bound`，不经过 `Database::execute_select_with_recursive_ctes`，因此 `WITH RECURSIVE ...` 直接调用返回 `BindError: Circular CTE reference: cnt`。CLI、`exec_script_json` 与库 API 均支持递归 CTE（A161–A164 与 `sqlopt_round10_syntax_test.mbt` 通过）。CI 冒烟已改用 `exec_script_json` 物化递归结果后再检查表，验证实际结果 `[1..5]`。后续可考虑让 bridge 的 inspect 路径也物化递归 CTE，以支持 Web Workbench 直接展示递归查询。
2. **已提交的 `web/sqlopt_engine.wasm` 过期**：仓库内 `web/sqlopt_engine.wasm`（`585,761` bytes，SHA-256 `df2099ea…`）来自 `d50986d`（早于 `2983ced` 的 WITH RECURSIVE 支持），实测对 `WITH RECURSIVE` 返回 `ParseError: Recursive CTEs are not supported`。CI 与 Pages workflow 都会从最新 `web_api` 重新构建 wasm，因此门禁与部署不受影响；但按 §6.1 发布门禁，**W4-05 发布前需重新构建并提交 `web/sqlopt_engine.wasm`**（本次按任务范围未修改二进制产物）。
3. **`docs/audits/round_10_backend_audit.md` 中关于 WITH RECURSIVE 的结论已过期**：该报告称当前实现拒绝 `WITH RECURSIVE`，但 `2983ced` 已实现递归 CTE（A161–A164、语法测试与本次冒烟均验证通过）。建议 W4-01/W4-03 在最终文档中同步修正该描述。
4. **`presets.length >= 12`**：当前 `get_presets_json` 返回 12 条 canonical TPC-H presets；若 W4-03 在 `web/index.html`/`web_api` 新增 Round 10 presets，需同步提高该下限。
5. **`moon.mod` description** 仍为 v1.4.0 计数（`75/75`、`108/108`），按契约 §6.2 由 W4-05 发布提交更新；本次未改动。

## 5. 未完成项 / 后续归属

- **未执行**：合并 Wave 1–3 PR 到 `main`、`git push`、创建/合并 PR、真实 GitHub Actions 运行（按任务约束仅本地模拟关键步骤）。
- **W4-03**：README/CHANGELOG/DESIGN/SKILL/quickstart/ROADMAP、`web/index.html` presets 与版本号、`CONFORMANCE.md`/`BENCHMARK.md` 文档同步。
- **W4-05**：重建并提交最新 `web/sqlopt_engine.wasm`、更新 `moon.mod` description、发布 0.15.0 / v1.5.0。
- **可选**：`pages.yml` 如需覆盖 `verified/**` 可加路径（wasm 不依赖证明，本次未加）。
