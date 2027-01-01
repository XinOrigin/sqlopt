# Round 10 发布状态复核

> 复核日期：2026-12-25
> 复核对象：`XinOrigin/sqlopt`，代码基线 `e691dfc`
> 说明：本报告只记录公开页面和本地可重现证据，不执行发布、登录、推送或外部发帖。

## 结论

`v1.5.0` / `0.15.0` 已经进入公开发布状态。GitHub tag、GitHub Release、mooncakes 文档页和 GitHub Pages 均可访问。旧版 mooncakes API 路径 `/api/v0/modules/XinOrigin/sqlopt` 当前返回 HTTP 404，因此本复核不宣称该 API 的版本字段或构建字段已验证。

## 已核验

| 项目 | 证据 | 结果 |
| :--- | :--- | :---: |
| Git 基线 | `git show e691dfc`，`origin/main` 和本地 `v1.5.0` 均指向 `e691dfc` | 通过 |
| 远程 tag | `git ls-remote --tags origin v1.5.0` 返回 `e691dfc... refs/tags/v1.5.0` | 通过 |
| GitHub Release | `https://github.com/XinOrigin/sqlopt/releases/tag/v1.5.0` HTTP 200，标题为 `Release v1.5.0 — Round 10` | 通过 |
| Mooncakes 文档页 | `https://mooncakes.io/docs/XinOrigin/sqlopt` HTTP 200 | 通过 |
| GitHub Pages | `https://xinorigin.github.io/sqlopt/` HTTP 200，页面包含 `sqlopt v1.5.0` 和 WasmGC 体积信息 | 通过 |
| 跟踪的 Wasm 产物 | `web/sqlopt_engine.wasm` 为 596,650 bytes，SHA-256 为 `c21010ec1f230f6bfcc33993464a7c688e3963863c9e36b73a4d2efb9f6d08f9` | 已记录 |
| 格式与类型检查 | `moon fmt --check`、`moon check --deny-warn --target all` | 通过 |
| WasmGC 测试 | `moon test --deny-warn --target wasm-gc` | 248/248 通过 |

## 未在本次复核执行

- `moon publish`、GitHub push、GitHub Actions 手动触发和 Pages 重新部署。
- 需要登录态的 `moon add XinOrigin/sqlopt` 临时项目安装验证。
- `moon test --deny-warn --target all` 的完整本机门禁。当前本机 MoonBit `0.1.20261119` 在 native 链接阶段触发 compiler ICE，错误涉及 `unsafe__make__and__blit` 和 `plan.PSortItem`，不是测试断言失败。
- MoonBit 论坛发帖和 `moonbitlang/skills` 上游 PR。

## 文档治理

- `PROPOSAL.md` 的 `0.15.0` 发布项已按公开证据勾选。
- `docs/release-0.15.0-checklist.md` 已标明历史快照属性，原始未勾选项保留作审计记录。
- `docs/audits/round_10_backend_audit.md` 已标明递归 CTE 的历史审计结论不能代表当前状态。
- 后续发布或社区介绍应引用本报告和 [CHANGELOG.md](../../CHANGELOG.md)，不要引用旧 API 路径的版本结果。

## 后续复核 · 开发分支

- GitHub Release `v1.5.0` 和远程 tag 已复核，远程、本地 tag 均指向 `e691dfc`。Pages 显示 `v1.5.0`，下载的 Wasm 与上表 SHA-256、596,650 字节一致。
- 在空的临时 HOME 中从仓库 `moon.mod` 读取模块名，`moon view` 显示 `0.15.0`，`moon add` 实际下载成功。手输模块名曾导致 HTTP 404，复核时以清单为准。用下载的库运行下方测试和 README 中适用于发布版的五项测试，四个后端各 6/6 通过。
- 开发源码的排名示例使用未发布的 `DENSE_RANK`，只在源码仓库运行。安装版测试使用 `RANK`。新差分报告见 [CONFORMANCE.md](../../CONFORMANCE.md)，其中 A183 显式记录了 SQLite 的字符解码差异。
- `moon package --list` 和 ZIP 内容检查通过。匿名环境的 `moon publish --dry-run` 返回 `Registry login is required`，未验证发布权限，未执行发布。

### 从独立项目验证发布版

在仓库根目录运行，使用新的临时目录。以下脚本只在该目录创建项目。

```bash
module_name=$(awk -F '"' '/^name = /{print $2; exit}' moon.mod)
example_dir=$(mktemp -d)
(
  set -e
  cd "$example_dir"
  printf 'name = "local/sqlopt_example"\nversion = "0.1.0"\n' > moon.mod
  moon add "$module_name@0.15.0"
  printf 'import {\n  "%s",\n} for "test"\n' "$module_name" > moon.pkg
  cat > example_test.mbt <<'MBT'
///|
test "public API: rank tied scores" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    "CREATE TABLE scores (id INT, points INT); INSERT INTO scores VALUES (1, 9), (2, 9), (3, 7);",
  )
  let result = db.query(
    "SELECT RANK() OVER (ORDER BY points DESC) AS rk FROM scores ORDER BY id",
  )
  assert_eq(result.rows.map(row => row[0].format()), ["1", "1", "3"])
}
MBT
  moon test --deny-warn --target all
)
```
