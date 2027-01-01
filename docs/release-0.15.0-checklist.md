# 发布核对单 — `0.15.0` / `v1.5.0`（Round 10）

> 状态：这是 2026-12-24 的发布准备历史快照。当前发布已完成，GitHub tag/release 为 `v1.5.0`，mooncakes 注册表版本为 `0.15.0`，Pages 在线入口可访问。
> 版本约定：mooncakes.io 在 MoonBit 1.0 GA 前只接受主版本 `0`，注册表版本为 **`0.15.0`**，GitHub tag/release 为 **`v1.5.0`**，两者内容一致（与 `v1.4.0` → `0.14.0` 相同约定）。
> 本文的未勾选项保留当时的执行记录，当前状态以 [`docs/audits/round_10_release.md`](audits/round_10_release.md) 为准。
> 核对日期：2026-12-24 ｜ 分支：`round10/release-prep` ｜ 基线：`round10/integration` @ `8d937f8` ｜ 契约：`R10-W4-05` / §6

## 1. 发布前门禁（§6.1）实测结果

工具链：`moon 0.1.20261218 (6ec65ea 2026-12-18)`、`moonc v1.0.0-rc3+59b6157b9`、Why3 1.6.0 + Z3 4.8.12、Python 3.12.3 / SQLite 3.45.1、Node `v22.12.0`（`/opt/node22/bin/node --experimental-wasm-imported-strings`）。

| 门禁 | 命令 | 实测输出 | 状态 |
| :--- | :--- | :--- | :---: |
| Wave 1–3 集成 | `git log --oneline 8d937f8` | `round10/integration` @ `8d937f8` 已包含 Wave 1–3 合并（`prove-setop-win`、`backend-audit`、`genbench`、`conformance`、`o8-bench` 等）；尚未合并到 `main` | ✅（待 W4-02 合并 `main`） |
| 格式 | `moon fmt --check` | exit 0（无输出） | ✅ |
| 接口刷新 | `moon info && git diff --exit-code` | `moon info` 无 `.mbti` 变更；`git diff --name-only -- '*.mbti'` 为空（提交后工作区干净时 `git diff --exit-code` 为 0） | ✅ |
| 类型检查（4 后端） | `moon check --deny-warn --target all` | `Finished. moon: ran 100 tasks, now up to date`，exit 0 | ✅ |
| 全量测试（4 后端） | `moon test --deny-warn --target all` | `Total tests: 248, passed: 248, failed: 0.` × `[wasm]` / `[wasm-gc]` / `[js]` / `[native]`（合计 **992/992**），exit 0 | ✅ |
| Release 构建（4 后端） | `moon build --target all --release` | exit 0；`cmd/main` 与 `web_api` 的 `wasm` / `wasm-gc` / `js` / `native` 共 8 个产物 | ✅ |
| 形式化证明（默认） | `moon prove --deny-warn verified` | `Succeeded: 92 goals proved`；`1 of 1 packages proved`；**92 goals / 44 定理**（`verified/invariants.mbt` 44 个 `pub fn`），0 超时，exit 0 | ✅ |
| machine_int 审计 | `MOON_PROVE_PRELUDE_OVERRIDE=/root/.moon/lib/prelude_proof_machine_int moon prove --deny-warn verified` | `Failed: 116 goals proved, 9 timeout`（共 125 goals）；9 个超时均为既有非线性算术目标（`and_selectivity_bp`、`containment_join_card`、`semi_join_card_bound`），**未新增超时**；exit 1 为预期 | ✅（记录项） |
| SQLite 差分一致性 | `python3 scripts/sqlite_conformance.py --levels O0,O7,O8 --markdown-report CONFORMANCE.md` | `180/180 passed (TPC-H: 12/12, Adversarial: 168/168) in 396.2 ms`；`Verified Engine Tiers: O0, O7, O8`；exit 0 | ✅ |
| genbench 门禁 | `python3 scripts/genbench_gate.py` | `[PASS] anti-overfit gate passed`；G01–G30；`Total Work: 694353 -> 694353 (+0.0%)`、`Logical Work: 810471 -> 810471 (+0.0%)`、`HolisticProgram coverage: 14/30`；wall-clock 仅参考（Exec +2.8%、Plan +19.6%） | ✅ |
| 安静机器 O8 重测 | W3-05 已提交 `BENCHMARK.md` + `docs/audits/round_10_o8_bench.md` | 文件已存在；`BENCHMARK.md` 开头仍保留旧计数（`108/108`、`237/237`、`G01–G20`），待 W4-03 更新 | ⚠️ 待 W4-03 |
| WasmGC 重建 + Node 22 冒烟 | 见 §2 | 已由最新 `web_api` 重建 `web/sqlopt_engine.wasm`（**596,650 bytes / 582.7 KiB**，gzip `209,790 bytes / 204.9 KiB`，SHA-256 `1648010e064c7ab1d5971950a391ed98f29c70fadd5915eade53a673eb42b89e`）；冒烟通过：5 导出、12 presets、9 档、19 条 featureQueries 全部 `exact_match`、`WITH RECURSIVE` 按 SQL 契约拒绝、视图 + `INSERT ... SELECT` 通过 | ✅ |
| 包内容 | `moon package --list` | 135 个文件（加入本核对单后为 136）；无 `_build/`、`.github/`、`.githooks/`、`AGENTS.md`、`.git/`、`.mooncakes/`、`.moonagent/`、`.DS_Store`；保留 `moon.mod`、README 链接的 `docs/`、`scripts/`、`web/` 文件 | ✅ |
| 发布预演 | `moon publish --dry-run` | `Check passed` → `validating packaged zip: .../XinOrigin-sqlopt-0.15.0.zip` → `running moon check on extracted package` → `Check passed` → `Server status: 202 Accepted`，exit 0 | ✅ |
| 跨后端/打包审计 | `docs/audits/round_10_backend_audit.md` | 已存在（W3-06，基线 `c8d59cf`）；其中 231 测试 / 596,650 bytes wasm 为当时快照，当前以本核对单的 248 测试 / 596,650 bytes 为准 | ✅（历史快照） |

### 1.1 说明与偏差

- **machine_int**：默认 `prelude_proof` 下 92/92 证毕；`prelude_proof_machine_int` 下 116/125 证毕、9 个非线性算术目标超时（与 Round 9 的 9 个超时同类，未新增）。`moon prove --deny-warn verified` 默认门禁通过。
- **CONFORMANCE.md**：已为 `180/180`（`O0, O7, O8`）。本次重跑仅 wall-clock 从 `387.0 ms` 变为 `396.2 ms`，为避免与 W4-03 文档改动重叠，保留原 wall-clock 行，未改报告内容。
- **WasmGC 重建**：审计时提交的 `web/sqlopt_engine.wasm`（596,650 bytes）构建于 `d50986d`，其后 `731c557` / `310e1da` 修改了 `exec/` 与 `optimizer/round10_like.mbt`，旧 wasm 已落后于最新 `web_api`。本次按 CI 相同参数用 `moon-wasm-opt -Oz` 重建并替换，冒烟通过。
- **GitHub issues**：`gh issue list -R XinOrigin/sqlopt --state open` 显示 R10 工作项 #17–#36 仍为 OPEN（含本 issue #36），需在集成/发布时关闭；未发现额外 blocker issue。

## 2. WasmGC 重建与 Node 22 冒烟

```bash
moon build web_api --target wasm-gc --release
"$HOME/.moon/bin/moon-wasm-opt" \
  --enable-gc --enable-reference-types --enable-multivalue \
  --enable-bulk-memory --enable-sign-ext \
  --enable-nontrapping-float-to-int --enable-mutable-globals \
  -Oz --strip-debug --strip-producers \
  _build/wasm-gc/release/build/web_api/web_api.wasm -o web/sqlopt_engine.wasm
```

| 产物 | 大小 | SHA-256 |
| :--- | ---: | :--- |
| `web/sqlopt_engine.wasm`（优化后） | **596,650 bytes（582.7 KiB）** | `1648010e064c7ab1d5971950a391ed98f29c70fadd5915eade53a673eb42b89e` |
| `web/sqlopt_engine.wasm` gzip -9 | **209,790 bytes（204.9 KiB）** | — |

Node 22 冒烟（`/opt/node22/bin/node --experimental-wasm-imported-strings`）：

```text
WasmGC Node 22 smoke test PASSED: 582.7 KiB, 12 presets, 9 tiers verified, 19 feature queries verified, WITH RECURSIVE rejected, view/INSERT SELECT verified.
```

- 5 个导出：`get_presets_json`、`reset_tpch_json`、`get_catalog_stats_json`、`exec_script_json`、`inspect_query_json`。
- 12 presets、9 档（末档 `O8_CompiledPipeline`），每档 `exact_match === true`。
- 19 条 featureQueries：6 条既有（CTE / USING / UNION / INTERSECT / EXCEPT / LIMIT overflow）+ 13 条 Round 10 新特性（RIGHT/FULL/NATURAL JOIN、窗口函数、IN-list、LIKE prefix、IS NULL、Top-K、WITH 列别名、UNION DISTINCT、负 OFFSET、重复列名、JSON 转义）；`WITH RECURSIVE` 按 SQL 契约断言拒绝（`ParseError: Recursive CTEs are not supported`）。
- 视图 + `INSERT ... SELECT` 冒烟通过。

## 3. 版本与文档更新（§6.2）

| 文件 | 状态 | 说明 |
| :--- | :---: | :--- |
| `moon.mod` | ✅ 已更新 | `version = "0.15.0"`（W3-06 已改）；`description` 更新为 Round 10 文案：新 SQL 表面、`92/92` prove goals / 44 定理、`180/180` conformance、G01–G30 genbench、`248/248` tests × 4 后端 |
| `verified/invariants.mbt` | ✅ 已修正 | 文件头注释旧计数 `86/86` / `110/119` 修正为 `92/92` / `116/125`（与实际 `moon prove` 输出一致，仅注释） |
| `web/sqlopt_engine.wasm` | ✅ 已重建 | 由最新 `web_api` 重建（见 §2） |
| `CHANGELOG.md` | ⏳ W4-03 | 需新增 `[0.15.0]` 条目与链接（当前最新为 `[0.14.0]`） |
| `README.mbt.md` / `README.zh-CN.md` | ⏳ W4-03 | 仍为 `75/75`、`108/108`、`73/73` 等旧计数 |
| `ROADMAP.md` / `PROPOSAL.md` / `SKILL.md` / `DESIGN.md` | ⏳ W4-03 | 仍含旧计数/版本号 |
| `docs/quickstart-zh.md` / `web/index.html` | ⏳ W4-03 | 版本号/预设待更新 |
| `BENCHMARK.md` | ⏳ W4-03 | 开头仍为 `108/108`、`237/237`、`G01–G20`；Round 10 重测数据已在文件中 |
| `CONFORMANCE.md` | ✅ 已为 180/180 | 由 W3-03/W3-06 更新；本次重跑确认一致 |
| `docs/genbench_baseline.md` / `bench_suite/genbench_baseline.json` | ✅ 已更新 | G01–G30（W3-04） |
| `docs/audits/round_10_backend_audit.md` / `round_10_o8_bench.md` | ✅ 已存在 | W3-06 / W3-05 |
| `docs/audits/round_10_release.md` | ⏳ 发布后 | 记录实际 `moon publish` 输出/时间、tag、Release、Pages、API 验证结果 |
| `.github/workflows/ci.yml` | ⏳ W4-02 | 仍为 6 条 featureQueries、步骤名 `G01–G20`；需按契约 §4 更新 |

## 4. 打包与 dry-run（§6.3）

```bash
git status --short          # 发布前需干净（本核对单提交后）
moon package --list         # 136 个文件；无 _build/.github/.githooks/AGENTS.md
moon publish --dry-run      # Check passed; Server status: 202 Accepted
```

- 包内保留：`moon.mod`、所有 `*.mbt` / `*.mbtp` / `*.mbti` / `moon.pkg`、`README*.md`、`docs/`、`scripts/`、`web/index.html`、`web/sqlopt_engine.wasm`。
- mooncakes 当前状态（`curl -s https://mooncakes.io/api/v0/modules/XinOrigin/sqlopt`）：`latest_version = 0.14.0`，`versions = ['0.14.0', '0.13.0']`，`build_status = success`；**`0.15.0` 尚未存在**，可发布。

## 5. 待执行的发布步骤（§6.4–§6.7，本次未执行）

> 前置条件：W4-02（CI/合并 `main`）与 W4-03（文档/CHANGELOG/README/ROADMAP/web）完成并合入；`moon login` 已登录 GitHub 账号 `XinOrigin`；工作区干净。

### 5.1 提交、发布、tag 与 GitHub Release（§6.4）

```bash
# 1. 提交发布变更（设备 git 自动附加 Co-authored-by trailer；不要手写）
git add moon.mod CHANGELOG.md README.mbt.md README.zh-CN.md ROADMAP.md PROPOSAL.md SKILL.md \
  docs/quickstart-zh.md web/index.html CONFORMANCE.md BENCHMARK.md docs/genbench_baseline.md \
  docs/audits/round_10_*.md docs/release-0.15.0-checklist.md
git commit -m "release: publish XinOrigin/sqlopt 0.15.0 to mooncakes.io"

# 2. 发布到 mooncakes.io（需已 moon login，GitHub 账号 XinOrigin）
moon publish

# 3. 打 tag 并推送
git tag v1.5.0
git push origin main
git push origin v1.5.0

# 4. 创建 GitHub Release（或使用 GitHub UI）
gh release create v1.5.0 --title "v1.5.0" --notes-file <(sed -n '/## \[0.15.0\]/,/## \[0.14.0\]/p' CHANGELOG.md)
```

- [ ] 发布提交信息为 `release: publish XinOrigin/sqlopt 0.15.0 to mooncakes.io`。
- [ ] `moon publish` 成功（记录输出/时间）。
- [ ] tag `v1.5.0` 指向发布提交；`git ls-remote --tags origin v1.5.0` 可验证。
- [ ] GitHub Release `v1.5.0` 已创建，release notes 与 CHANGELOG `[0.15.0]` 一致；页面 `https://github.com/XinOrigin/sqlopt/releases/tag/v1.5.0` 可访问。

### 5.2 GitHub Pages 部署（§6.5）

- [ ] 确认 `web/sqlopt_engine.wasm` 为最新构建（本次已重建，SHA-256 `1648010e...`）；`web/index.html` 版本/预设已由 W4-03 更新。
- [ ] push 到 `main` 且触及 `web/**`、`web_api/**`、`sql/**`、`plan/**`、`optimizer/**`、`exec/**`、`types/**`、`stats/**`、`bench_suite/**`、`moon.mod` 会自动触发 Pages；也可 `gh workflow run pages.yml`。
- [ ] 查看 Actions `Deploy Web Workbench to GitHub Pages` 成功；访问 `https://xinorigin.github.io/sqlopt/`：
  - 页面加载新 wasm（无 404/控制台错误）；
  - 预设查询可运行，9 档计划卡片显示；
  - 新特性查询（RIGHT/FULL JOIN、窗口函数、IN-list、LIKE prefix、IS NULL、Top-K、NATURAL JOIN、UNION DISTINCT、WITH RECURSIVE）在浏览器中可执行且 `O0 vs O8 Diff` 一致。

### 5.3 mooncakes API 验证（§6.6）

```bash
# 1. 模块元数据与版本列表
curl -s https://mooncakes.io/api/v0/modules/XinOrigin/sqlopt | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("latest:", d["latest_version"], "version:", d["version"], "build:", d["build_status"])
print("versions:", [v["version"] for v in d["versions"]])
print("metadata.version:", d["metadata"]["version"])
print("description:", d["metadata"]["description"][:120])
assert d["latest_version"] == "0.15.0"
assert d["version"] == "0.15.0"
assert d["metadata"]["version"] == "0.15.0"
assert d["build_status"] == "success"
assert "0.15.0" in [v["version"] for v in d["versions"]]
print("mooncakes API verification PASSED")
'
# 2. 文档页
curl -s -o /dev/null -w "%{http_code}\n" https://mooncakes.io/docs/XinOrigin/sqlopt
# 3. 新项目安装验证
mkdir -p /tmp/sqlopt-install-check && cd /tmp/sqlopt-install-check
moon new --name install_check 2>/dev/null || true
# 在临时模块中：moon add XinOrigin/sqlopt && moon check
```

- [ ] API 返回 `latest_version == "0.15.0"`、`version == "0.15.0"`、`metadata.version == "0.15.0"`、`build_status == "success"`、`versions` 含 `0.15.0`。
- [ ] `metadata.description` 已更新为 Round 10 描述（新特性/计数）。
- [ ] `https://mooncakes.io/docs/XinOrigin/sqlopt` 返回 200 且显示 0.15.0 文档。
- [ ] 临时项目 `moon add XinOrigin/sqlopt` 解析到 `0.15.0`，`moon check` 通过。

### 5.4 发布后检查（§6.7）

- [ ] `main` 分支 CI（4 后端矩阵、formal-verification、conformance-and-wasmgc、genbench）全绿。
- [ ] GitHub Release 页面、tag、Pages、mooncakes 页面四处版本一致（`v1.5.0` / `0.15.0`）。
- [ ] `CHANGELOG.md` 的 `[Unreleased]` 链接指向 `v1.5.0...HEAD`；`ROADMAP.md` 已勾选 v1.5.0。
- [ ] 记录发布结果到 `docs/audits/round_10_release.md`（或 `final_acceptance_audit.md` 追加 Round 10 章节）。
- [ ] 社区公告/更新（W4-04）：`moonbitlang/skills` PR、walkthrough、good first issues 状态同步。

## 6. 本次发现的问题与修复

1. **`moon.mod` description 过期**：仍为 v1.4.0 文案（`75/75`、`27 theorems`、`108/108`）。已更新为 Round 10 文案（`92/92` goals / 44 定理、`180/180` conformance、G01–G30、`248/248` tests × 4 后端、新 SQL 表面）。
2. **`verified/invariants.mbt` 头注释过期**：`86/86` / `110/119` 与实际 `moon prove`（`92/92` / `116/125`）不符。已修正为实际计数（仅注释，无行为变化）。
3. **`web/sqlopt_engine.wasm` 落后于最新 `web_api`**：旧文件 596,650 bytes（构建于 `d50986d`），未包含其后 `731c557` / `310e1da` 对 `exec/` 与 `optimizer/round10_like.mbt` 的改动。已按 CI 相同参数重建为 596,650 bytes，并通过完整 Node 22 冒烟（19 featureQueries + 视图/INSERT SELECT）。
4. **W4-03 文档仍含旧计数**：`README*.md`、`DESIGN.md`、`PROPOSAL.md`、`SKILL.md`、`ROADMAP.md`、`BENCHMARK.md`、`CHANGELOG.md`、`web/index.html` 仍为 v1.4.0 数字；按分工未在本分支修改，需 W4-03 完成后再执行发布提交。
5. **W4-02 CI 仍为旧门禁**：`.github/workflows/ci.yml` 的 Node 22 冒烟仍只有 6 条 featureQueries，genbench 步骤名仍为 `G01–G20`；按分工未修改，需 W4-02 更新。
6. **`CONFORMANCE.md` wall-clock 噪声**：重跑得到 `396.2 ms`（原 `387.0 ms`），内容与 180/180 结论不变；保留原值以避免与 W4-03 改动重叠。

## 7. 未完成项

- 实际发布动作全部未执行：`moon publish`、`git tag v1.5.0`、`git push`、GitHub Release、Pages 部署、mooncakes API 验证、`moon add` 安装验证。
- W4-02：CI 门禁更新、`round10/**` 分支过滤、合并 `round10/integration` 到 `main`。
- W4-03：README EN/ZH、CHANGELOG `[0.15.0]`、ROADMAP、PROPOSAL、SKILL、DESIGN、BENCHMARK、quickstart、`web/index.html` 更新。
- W4-04：社区 PR / walkthrough / good first issues。
- 发布后：`docs/audits/round_10_release.md` 记录实际发布结果。
