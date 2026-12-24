#!/usr/bin/env python3
"""Anti-overfit gate for Round 9+ using the 30-query generalized workload.

The canonical 12-query TPC-H suite (`Q01`–`Q12`) is the optimization target;
this gate guards against overfitting it by checking a second workload
(`G01`–`G30`, `bench_suite/gen_workload.mbt`) that exercises DISTINCT,
LIMIT/OFFSET, multi-key GROUP BY, 4-table snowflakes, LEFT JOIN, EXISTS/IN,
string filters, HAVING, derived tables, comma joins, scalar aggregates, and
Round 10 shapes (RIGHT/FULL OUTER/NATURAL JOIN, window functions, large IN
lists, LIKE prefix ranges, IS NULL probes, Top-K heaps, CTE column aliases,
and UNION DISTINCT).

Checks:
  1. Bit-exact semantic equivalence `O7 === O0_Baseline` on all 30 queries
     (`main.exe --genbench-check 2`), including `GENBENCH_EQ` O8 work/logical
     work equality fields.
  2. Deterministic operator work / logical work at `--scale` (default 50)
     against the checked-in baseline JSON (default tolerance 5% total, 25%
     per query with a 50-work absolute floor).
  3. Per-query O8 parity (`work`, `logical_work`, `rows`) with O7 at `--scale`.
  4. Wall-clock exec / planner time (min of `--runs` runs) against baseline
     (default tolerance 50% to absorb shared-machine noise).

Usage:
  python3 scripts/genbench_gate.py                 # verify against baseline
  python3 scripts/genbench_gate.py --update-baseline  # refresh baseline JSON
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_BIN = (
    REPO_ROOT / "_build" / "native" / "release" / "build" / "cmd" / "main" / "main.exe"
)
DEFAULT_BASELINE = REPO_ROOT / "bench_suite" / "genbench_baseline.json"


def run_cli(bin_path: Path, args: list[str]) -> str:
    proc = subprocess.run(
        [str(bin_path), *args],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"`{bin_path.name} {' '.join(args)}` failed (exit {proc.returncode}):\n"
            f"{proc.stdout[-1000:]}\n{proc.stderr[-1000:]}"
        )
    return proc.stdout


def parse_genbench_json(stdout: str) -> dict:
    for line in reversed(stdout.splitlines()):
        if line.startswith("GENBENCH_JSON:"):
            return json.loads(line[len("GENBENCH_JSON:") :])
    raise RuntimeError("GENBENCH_JSON line not found in CLI output")


def parse_kv_fields(line: str) -> dict[str, str]:
    fields: dict[str, str] = {}
    for token in line.split():
        if "=" in token:
            key, value = token.split("=", 1)
            fields[key] = value
    return fields


def pct(base: float, cur: float) -> str:
    if base == 0:
        return "n/a"
    return f"{(cur - base) / base * 100.0:+.1f}%"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin", type=Path, default=DEFAULT_BIN)
    parser.add_argument("--baseline", type=Path, default=DEFAULT_BASELINE)
    parser.add_argument("--scale", type=int, default=50)
    parser.add_argument("--level", type=str, default="O7")
    parser.add_argument("--check-scale", type=int, default=2)
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--work-tol", type=float, default=0.05)
    parser.add_argument("--logical-tol", type=float, default=0.05)
    parser.add_argument("--query-work-tol", type=float, default=0.25)
    parser.add_argument("--query-work-floor", type=int, default=50)
    parser.add_argument(
        "--time-tol",
        type=float,
        default=0.0,
        help="Wall-clock tolerance (0 = advisory only; wall-clock is noisy on shared machines)",
    )
    parser.add_argument("--update-baseline", action="store_true")
    args = parser.parse_args(argv)

    if not args.bin.is_file():
        print(
            f"[ERROR] binary not found: {args.bin}\n"
            "Build it first: `moon build cmd/main --target native --release`",
            file=sys.stderr,
        )
        return 2

    # 1. Bit-exact equivalence check (O7 === O0_Baseline).
    eq_out = run_cli(args.bin, ["--genbench-check", str(args.check_scale)])
    eq_line = next(
        (ln for ln in eq_out.splitlines() if ln.startswith("GENBENCH_EQ:")), ""
    )
    if "queries=30" not in eq_line:
        print(f"[FAIL] equivalence check did not cover 30 queries: {eq_line}")
        return 1
    if not eq_line.startswith("GENBENCH_EQ:PASS"):
        print(f"[FAIL] equivalence check: {eq_line or eq_out[-500:]}")
        return 1
    eq_fields = parse_kv_fields(eq_line)
    try:
        o7_work = int(eq_fields["o7_work"])
        o8_work = int(eq_fields["o8_work"])
        o7_logical = int(eq_fields["o7_logical"])
        o8_logical = int(eq_fields["o8_logical"])
    except (KeyError, ValueError):
        print(f"[FAIL] GENBENCH_EQ missing O8 work/logical fields: {eq_line}")
        return 1
    if o8_work != o7_work or o8_logical != o7_logical:
        print(
            f"[FAIL] GENBENCH_EQ O8 work mismatch: O7 work={o7_work} "
            f"logical={o7_logical} vs O8 work={o8_work} logical={o8_logical}"
        )
        return 1
    print(f"[PASS] {eq_line}")

    # 2. Run the generalized suite at SF=scale, taking min wall-clock over runs.
    runs = []
    for _ in range(max(1, args.runs)):
        runs.append(parse_genbench_json(run_cli(args.bin, ["--genbench", str(args.scale), args.level])))
    work_set = {r["total_work"] for r in runs}
    logical_set = {r["total_logical_work"] for r in runs}
    if len(work_set) != 1 or len(logical_set) != 1:
        print(f"[ERROR] non-deterministic work across runs: {work_set} / {logical_set}")
        return 2
    cur = dict(runs[0])
    cur["total_exec_us"] = min(r["total_exec_us"] for r in runs)
    cur["total_plan_us"] = min(r["total_plan_us"] for r in runs)
    for i, q in enumerate(cur["queries"]):
        q["exec_us"] = min(r["queries"][i]["exec_us"] for r in runs)
        q["plan_us"] = min(r["queries"][i]["plan_us"] for r in runs)
    cur["holistic"] = sum(1 for q in cur["queries"] if q["holistic"])

    # 2b. O8 compiled pipeline must match O7 deterministic work/logical work
    # per query (work, logical_work, rows) as well as in total.
    if args.level == "O7":
        o8 = parse_genbench_json(run_cli(args.bin, ["--genbench", str(args.scale), "O8"]))
        if (
            o8["total_work"] != cur["total_work"]
            or o8["total_logical_work"] != cur["total_logical_work"]
        ):
            print(
                f"[FAIL] O8 work mismatch: O7 work={cur['total_work']} "
                f"logical={cur['total_logical_work']} vs O8 work={o8['total_work']} "
                f"logical={o8['total_logical_work']}"
            )
            return 1
        o7_q = {q["id"]: q for q in cur["queries"]}
        o8_q = {q["id"]: q for q in o8["queries"]}
        if list(o7_q) != list(o8_q):
            print(
                f"[FAIL] O8 query set mismatch: O7 {list(o7_q)} vs O8 {list(o8_q)}"
            )
            return 1
        o8_mismatches: list[str] = []
        for qid, q7 in o7_q.items():
            q8 = o8_q[qid]
            for field in ("work", "logical_work", "rows"):
                if q8[field] != q7[field]:
                    o8_mismatches.append(
                        f"{qid} {field}: O7={q7[field]} vs O8={q8[field]}"
                    )
        if o8_mismatches:
            print("[FAIL] O8 per-query mismatch:")
            for m in o8_mismatches:
                print(f"  - {m}")
            return 1
        print(
            f"[PASS] O8_CompiledPipeline work == O7 work "
            f"({o8['total_work']} / {o8['total_logical_work']}); "
            f"per-query work/logical_work/rows match on {len(o7_q)} queries"
        )

    if args.update_baseline:
        args.baseline.parent.mkdir(parents=True, exist_ok=True)
        args.baseline.write_text(json.dumps(cur, indent=2) + "\n")
        print(f"[INFO] baseline written to {args.baseline}")
        return 0

    if not args.baseline.is_file():
        print(f"[ERROR] baseline not found: {args.baseline} (use --update-baseline)")
        return 2
    base = json.loads(args.baseline.read_text())
    if base.get("scale") != cur.get("scale") or base.get("level") != cur.get("level"):
        print(
            f"[FAIL] baseline mismatch: baseline is scale={base.get('scale')} "
            f"level={base.get('level')}, current is scale={cur.get('scale')} "
            f"level={cur.get('level')} (use matching --scale/--level or --update-baseline)"
        )
        return 1
    base_ids = [q["id"] for q in base.get("queries", [])]
    cur_ids = [q["id"] for q in cur.get("queries", [])]
    if base_ids != cur_ids:
        print(f"[FAIL] query set mismatch: baseline {base_ids} vs current {cur_ids}")
        return 1

    failures: list[str] = []
    if cur["total_work"] > base["total_work"] * (1.0 + args.work_tol):
        failures.append(
            f"total_work regression: {base['total_work']} -> {cur['total_work']} "
            f"({pct(base['total_work'], cur['total_work'])})"
        )
    if cur["total_logical_work"] > base["total_logical_work"] * (1.0 + args.logical_tol):
        failures.append(
            f"total_logical_work regression: {base['total_logical_work']} -> "
            f"{cur['total_logical_work']} "
            f"({pct(base['total_logical_work'], cur['total_logical_work'])})"
        )
    warnings: list[str] = []
    if args.time_tol > 0.0:
        if cur["total_exec_us"] > base["total_exec_us"] * (1.0 + args.time_tol):
            failures.append(
                f"total_exec_us regression: {base['total_exec_us']:.1f} -> "
                f"{cur['total_exec_us']:.1f} ({pct(base['total_exec_us'], cur['total_exec_us'])})"
            )
        if cur["total_plan_us"] > base["total_plan_us"] * (1.0 + args.time_tol):
            failures.append(
                f"total_plan_us regression: {base['total_plan_us']:.1f} -> "
                f"{cur['total_plan_us']:.1f} ({pct(base['total_plan_us'], cur['total_plan_us'])})"
            )
    else:
        if cur["total_exec_us"] > base["total_exec_us"] * 1.5:
            warnings.append(
                f"total_exec_us advisory: {base['total_exec_us']:.1f} -> "
                f"{cur['total_exec_us']:.1f} ({pct(base['total_exec_us'], cur['total_exec_us'])})"
            )
        if cur["total_plan_us"] > base["total_plan_us"] * 1.5:
            warnings.append(
                f"total_plan_us advisory: {base['total_plan_us']:.1f} -> "
                f"{cur['total_plan_us']:.1f} ({pct(base['total_plan_us'], cur['total_plan_us'])})"
            )

    base_q = {q["id"]: q for q in base["queries"]}
    print(
        f"\n### Generic 30-Query Anti-Overfit Gate (`{cur['level']}`, scale={cur['scale']})"
    )
    print(
        f"- Total Work: {base['total_work']} -> **{cur['total_work']}** "
        f"({pct(base['total_work'], cur['total_work'])})"
    )
    print(
        f"- Logical Work: {base['total_logical_work']} -> **{cur['total_logical_work']}** "
        f"({pct(base['total_logical_work'], cur['total_logical_work'])})"
    )
    print(
        f"- Exec (us, min of {args.runs}): {base['total_exec_us']:.1f} -> "
        f"**{cur['total_exec_us']:.1f}** "
        f"({pct(base['total_exec_us'], cur['total_exec_us'])})"
    )
    print(
        f"- Plan (us, min of {args.runs}): {base['total_plan_us']:.1f} -> "
        f"**{cur['total_plan_us']:.1f}** "
        f"({pct(base['total_plan_us'], cur['total_plan_us'])})"
    )
    print(
        f"- HolisticProgram coverage: {base.get('holistic', '?')}/30 -> "
        f"{cur['holistic']}/30"
    )
    print(
        "\n| Query | Work (base -> cur) | Logical (base -> cur) | Exec us (base -> cur) | Holistic |"
    )
    print("| :--- | ---: | ---: | ---: | :---: |")
    for q in cur["queries"]:
        bq = base_q.get(q["id"], {})
        bw = bq.get("work", 0)
        bl = bq.get("logical_work", 0)
        be = bq.get("exec_us", 0.0)
        print(
            f"| {q['id']} | {bw} -> {q['work']} ({pct(bw, q['work'])}) | "
            f"{bl} -> {q['logical_work']} ({pct(bl, q['logical_work'])}) | "
            f"{be:.1f} -> {q['exec_us']:.1f} | {'yes' if q['holistic'] else 'no'} |"
        )
        if (
            q["work"] > bw * (1.0 + args.query_work_tol)
            and q["work"] - bw > args.query_work_floor
        ):
            failures.append(
                f"{q['id']} work regression: {bw} -> {q['work']} "
                f"({pct(bw, q['work'])})"
            )

    if warnings:
        print("[INFO] wall-clock advisories (not enforced; deterministic work/logical are the gate):")
        for w in warnings:
            print(f"  - {w}")
    if failures:
        print("[FAIL] anti-overfit gate failed:")
        for f in failures:
            print(f"  - {f}")
        return 1
    print("[PASS] anti-overfit gate passed (equivalence + deterministic work/logical within tolerance)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
