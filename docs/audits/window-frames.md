# Aggregate window frames on the development branch

See the [ROWS and RANGE implementation](../../exec/window_frame.mbt) and the [differential report](../../CONFORMANCE.md). The published `0.15.0` package and Pages bundle still use default frames.

## Decimal boundaries

[SQLite frame boundaries](https://sqlite.org/windowfunctions.html#frame_boundaries) use addition. For descending `RANGE 0.1 PRECEDING` at 0.3, the 0.4 key qualifies because `0.4 <= 0.3 + 0.1`. SQLite 3.54.1 uses subtraction here and excludes that key. SQLite 3.55.0 includes it. A198 and the frame matrix use the native window on SQLite 3.55 or newer. On older SQLite versions they reverse the ordering and swap the bounds for descending fractional ranges, preserving the same set of rows for the aggregate. The sqlopt query is unchanged.

## Local checks

The run used MoonBit 0.1.20261218, moonc v1.0.0-rc3+59b6157b9, Z3 4.13.4 and Python 3.12.16 with SQLite 3.45.1. See the [toolchain notes](moonbit-native-ice.md) for the older native linker failure.

```bash
moon info && moon fmt && moon fmt --check
git diff --exit-code -- '*.mbti'
moon check --deny-warn --target all
moon test --deny-warn --target all
moon prove --deny-warn verified
moon build --target all --release
python3 scripts/sqlite_conformance.py --levels O0,O1,O2,O3,O4,O5,O6,O7,O8 --quiet
python3 -B scripts/window_frame_gate.py --levels O0,O1,O2,O3,O4,O5,O6,O7,O8
python3 scripts/sqlite_conformance.py --bin _build/js/release/build/cmd/main/main.js --quiet
python3 -B scripts/window_frame_gate.py --bin _build/js/release/build/cmd/main/main.js
python3 scripts/genbench_gate.py
moon package --list
```

- The four backends each passed 270 tests, including 11 frame tests and 7 README examples. Default proof mode reported 46 proved goals. The new contracts cover clipped row offsets and normalization of empty intervals. The historical machine-integer run predates these contracts.
- Native O0–O8 and JS O0/O7/O8 each passed all 212 [report queries](../../CONFORMANCE.md) and a separate 896 frame combinations per tier. A198 covers asymmetric decimal rounding. The matrix uses SQLite NULL ordering modifiers to match sqlopt.
- An exploratory matrix with an upper offset of 2,147,483,647 hit a local 50,000 SQLite VM step budget in 12 combinations with two FOLLOWING bounds. The other 884 cases matched at O0 and O8 after the rounding fix. The checked-in matrix uses 32 for an offset beyond the 12-row partition and runs every combination. MoonBit tests exercise the Int32 limit directly.
- The CI smoke script ran locally with Node 22.23.5 on a separate WasmGC build. All five exports, 12 presets, nine tiers, 19 feature queries, explicit frame values, recursive CTE and view/insert checks passed. The optimized file measured 601,667 bytes, or 212,777 bytes with `gzip -n -9`. The tracked release binary was unchanged.
- The package list included the new frame modules and test script.

## Timing follow-up

The G01–G30 gate passed with SF=50 O7 work 694,353 and logical work 810,471. All 30 queries retained O7/O8 parity. The first run warned about execution and planning time compared with the historical baseline (+65.1% and +54.9%).

To compare builds on the same host, the MoonBit sources before explicit frame support were built with the same toolchain. Six runs per binary of `main.exe --genbench 50 O7` alternated which build ran first. Median total execution time was 117.6 ms before and 100.5 ms after. Median planning time was 239.3 µs before and 213.7 µs after. Per-query work, logical work and row counts matched in every run. Timing varied considerably. These observations do not establish a speedup. The checked-in baseline is unchanged.
