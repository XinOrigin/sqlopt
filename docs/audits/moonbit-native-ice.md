# MoonBit native linker ICE 复现记录

> 记录日期：2026-12-25
> 项目基线：`xinorigin/sqlopt`，`e691dfc`
> 用途：为 M0 工具链治理保留本地失败证据，不把编译器崩溃误报成 SQL 语义回归。

## 环境

```text
moon 0.1.20261119 (738607b 2026-11-19)
moonc v0.10.22+124d61d05 (2026-11-19)
macOS native target: aarch64-apple-darwin
```

## 命令和结果

通过的门禁如下。

```bash
moon fmt --check
moon check --deny-warn --target all
moon test --deny-warn --target wasm-gc
```

结果为格式检查通过、四后端类型检查通过、WasmGC `248/248` 通过。

失败命令如下。

```bash
moon test --deny-warn --target all
```

失败发生在 native 链接阶段，错误摘要如下。

```text
moonc version: v0.10.22+124d61d05
Machine_error(kind=unsupported; who="Machine_of_clam_lower.lower_array_make";
message="uninitialized non-null GC ref arrays are not lowered")
function="@_M0MPB18UninitializedArray23unsafe__make__and__blitGRP39XinOrigin6sqlopt4plan9PSortItemE"
```

同一轮输出中没有 SQL 测试断言失败。错误涉及 `plan.PSortItem` 的 native lowering，属于 MoonBit 编译器或后端兼容性问题。

## 后续动作

- [x] 在独立安装的新版 stable 上重新执行四目标测试，包含 native。
- 仅当新版也可复现时提交包含 `moon version --all`、最小 `plan/PSortItem` 触发路径和完整 compiler ICE 的上游报告。
- CI 保留四目标门禁。社区 setup action 固定为 `04293a8a813bfd4b6c2fce22701b52ae1050d100`，默认安装 `latest`，编译器版本随时间变化。nightly 探测应独立于发布检查。

## 升级复核

macOS arm64 上，旧工具链再次触发同一 ICE。隔离安装官方 stable 后，原样导出该提交并运行 `moon check --deny-warn --target all` 和 `moon test --deny-warn --target all`，四个后端各 249/249 通过。无需修改 `PSortItem` 或跳过 native。全局工具链保持原状。

- 通过版本为 `moon 0.1.20261218 (6ec65ea)`、`moonc v1.0.0-rc3+59b6157b9`、`moonrun 0.1.20261218`。
- 使用 Z3 4.13.4 执行默认 `moon prove --deny-warn verified`，报告 1/1 包、44 个目标通过。历史发布文档的 92 个目标是历史输出，复核按当前命令实际报告记录。
- 贡献者先看 `moon version --all`。若遇到上述 ICE，可切换到已验证版本，依次运行 `moon info`、`moon fmt --check`、四后端检查与测试。旧版生成的接口文件首行也可能不同。
