#!/usr/bin/env python3
"""Quiet-machine O7/O8 interleaved benchmark driver (R10-7 / R10-W3-05).

Protocol:
  - Quiet check: load average must be <= `--max-load` (default
    `0.5 * cpu_count`). `--require-quiet` is on by default; `--allow-busy`
    (or `--no-require-quiet`) skips the check. Load source `auto` prefers
    container-scoped `/proc/loadavg` on Linux (lxcfs) and falls back to
    `os.getloadavg()`; `--load-source proc|getloadavg` forces one source.
    Host-wide `os.getloadavg()` is always recorded as `host_loadavg`.
    If loadavg is unavailable, the check is recorded as "unavailable" and
    skipped.
  - Runs `main.exe --o8-bench <scale> <reps> <warmup>` `--runs` times
    (default 5). Each process run interleaves O7/O8 per query (rep parity)
    and reports per-query medians plus deterministic work/logical work.
  - Across process runs, per-query median-of-medians; totals are sums of
    per-query medians (not a total-time median).
  - Every run must report `exact_match=true` and `work_equal=true`, and the
    deterministic work/logical work must be identical across runs.
  - Wall-clock is advisory on shared machines (`genbench_gate.py --time-tol 0`);
    deterministic work/logical work are the hard gate.

Usage:
  python3 scripts/o8_bench.py --require-quiet
  python3 scripts/o8_bench.py --allow-busy --runs 3 --json-out /tmp/o8.json
  python3 scripts/o8_bench.py --self-test
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import math
import os
import platform
import shutil
import subprocess
import sys
import time
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_BIN = (
    REPO_ROOT / "_build" / "native" / "release" / "build" / "cmd" / "main" / "main.exe"
)


def median(values: list[float]) -> float:
    """Median of finite values; empty (or all non-finite) -> 0.0."""
    vals = sorted(float(v) for v in values if math.isfinite(float(v)))
    n = len(vals)
    if n == 0:
        return 0.0
    mid = n // 2
    if n % 2 == 1:
        return vals[mid]
    return (vals[mid - 1] + vals[mid]) / 2.0


def median_of_medians(sample_groups: list[list[float]]) -> float:
    """Median of each group's median, then median across groups."""
    return median([median(group) for group in sample_groups])


def parse_loadavg_text(text: str) -> tuple[float, float, float] | None:
    parts = text.split()
    if len(parts) < 3:
        return None
    try:
        return float(parts[0]), float(parts[1]), float(parts[2])
    except ValueError:
        return None


def read_loadavg(source: str = "auto") -> tuple[tuple[float, float, float] | None, str]:
    """Read load average.

    On Linux containers `/proc/loadavg` is container-scoped (e.g. lxcfs) while
    `os.getloadavg()` goes through libc `sysinfo()` and reports host-wide load.
    `auto` prefers `/proc/loadavg` when readable, then falls back to
    `os.getloadavg()`; `proc` / `getloadavg` force one source.
    """
    if source in ("auto", "proc"):
        try:
            with open("/proc/loadavg", "r", encoding="utf-8") as f:
                parsed = parse_loadavg_text(f.read())
            if parsed is not None:
                return parsed, "proc"
        except OSError:
            pass
        if source == "proc":
            return None, "unavailable"
    if source in ("auto", "getloadavg"):
        try:
            la = os.getloadavg()
            return (float(la[0]), float(la[1]), float(la[2])), "getloadavg"
        except (OSError, AttributeError):
            pass
    return None, "unavailable"


def get_host_loadavg() -> tuple[float, float, float] | None:
    try:
        la = os.getloadavg()
        return float(la[0]), float(la[1]), float(la[2])
    except (OSError, AttributeError):
        return None


def quiet_threshold(cpu_count: int | None, max_load: float | None = None) -> float:
    if max_load is not None:
        return float(max_load)
    return 0.5 * float(cpu_count or 1)


def check_quiet(
    load1: float | None,
    cpu_count: int | None,
    max_load: float | None = None,
    require_quiet: bool = True,
    allow_busy: bool = False,
) -> tuple[bool, str, str]:
    """Return (ok, status, message) for the quiet-machine check."""
    threshold = quiet_threshold(cpu_count, max_load)
    if load1 is None:
        return True, "unavailable", "loadavg unavailable; quiet check skipped"
    if allow_busy or not require_quiet:
        return (
            True,
            "skipped",
            f"loadavg={load1:.2f} (threshold {threshold:.2f}); quiet check skipped",
        )
    if load1 <= threshold:
        return (
            True,
            "pass",
            f"loadavg={load1:.2f} <= threshold {threshold:.2f} (cpu_count={cpu_count})",
        )
    return (
        False,
        "fail",
        f"loadavg={load1:.2f} > threshold {threshold:.2f} (cpu_count={cpu_count}); "
        "wait for load to drop or pass --allow-busy",
    )


def quiet_exit_code(
    load1: float | None,
    cpu_count: int | None,
    require_quiet: bool = True,
    allow_busy: bool = False,
    max_load: float | None = None,
) -> int:
    ok, _, _ = check_quiet(load1, cpu_count, max_load, require_quiet, allow_busy)
    return 0 if ok else 1


def parse_o8_bench_json(stdout: str) -> dict:
    for line in reversed(stdout.splitlines()):
        if line.startswith("O8_BENCH_JSON:"):
            return json.loads(line[len("O8_BENCH_JSON:") :])
    raise RuntimeError("O8_BENCH_JSON line not found in CLI output")


def validate_run(run: dict) -> None:
    if not run.get("work_equal", False):
        raise RuntimeError("CLI reported work_equal=false")
    for q in run.get("queries", []):
        if not q.get("exact_match", False):
            raise RuntimeError(f"query {q.get('id')} exact_match=false")
        if q.get("o7_work") != q.get("o8_work") or q.get("o7_logical") != q.get(
            "o8_logical"
        ):
            raise RuntimeError(f"query {q.get('id')} O7/O8 work mismatch")


def aggregate_runs(runs: list[dict]) -> dict:
    if not runs:
        raise RuntimeError("no runs to aggregate")
    for run in runs:
        validate_run(run)
    ids0 = [q["id"] for q in runs[0]["queries"]]
    for run in runs[1:]:
        if [q["id"] for q in run["queries"]] != ids0:
            raise RuntimeError("query set differs across runs")
    work_sigs = {
        (
            tuple(q["o7_work"] for q in run["queries"]),
            tuple(q["o7_logical"] for q in run["queries"]),
        )
        for run in runs
    }
    if len(work_sigs) != 1:
        raise RuntimeError(f"non-deterministic work across runs: {work_sigs}")

    queries = []
    for i, qid in enumerate(ids0):
        qs = [run["queries"][i] for run in runs]
        o7_exec = median_of_medians([[q["o7_exec_us"]] for q in qs])
        o8_exec = median_of_medians([[q["o8_exec_us"]] for q in qs])
        o7_plan = median_of_medians([[q["o7_plan_us"]] for q in qs])
        o8_plan = median_of_medians([[q["o8_plan_us"]] for q in qs])
        speedup = o7_exec / o8_exec if o8_exec > 0.0 else 0.0
        queries.append(
            {
                "id": qid,
                "o7_exec_us": o7_exec,
                "o8_exec_us": o8_exec,
                "speedup": speedup,
                "o7_plan_us": o7_plan,
                "o8_plan_us": o8_plan,
                "o7_work": qs[0]["o7_work"],
                "o8_work": qs[0]["o8_work"],
                "o7_logical": qs[0]["o7_logical"],
                "o8_logical": qs[0]["o8_logical"],
                "holistic": bool(qs[0]["holistic"]),
                "exact_match": all(bool(q["exact_match"]) for q in qs),
            }
        )
    total_o7_exec = sum(q["o7_exec_us"] for q in queries)
    total_o8_exec = sum(q["o8_exec_us"] for q in queries)
    total_o7_plan = sum(q["o7_plan_us"] for q in queries)
    total_o8_plan = sum(q["o8_plan_us"] for q in queries)
    total_speedup = total_o7_exec / total_o8_exec if total_o8_exec > 0.0 else 0.0
    work_equal = all(
        q["o7_work"] == q["o8_work"] and q["o7_logical"] == q["o8_logical"]
        for q in queries
    )
    return {
        "scale": runs[0].get("scale"),
        "reps": runs[0].get("reps"),
        "warmup": runs[0].get("warmup"),
        "queries": queries,
        "total_o7_exec_us": total_o7_exec,
        "total_o8_exec_us": total_o8_exec,
        "total_speedup": total_speedup,
        "total_o7_plan_us": total_o7_plan,
        "total_o8_plan_us": total_o8_plan,
        "total_work": sum(q["o7_work"] for q in queries),
        "total_logical_work": sum(q["o7_logical"] for q in queries),
        "holistic": sum(1 for q in queries if q["holistic"]),
        "work_equal": work_equal,
        "exact_match": all(q["exact_match"] for q in queries),
    }


def cpu_model() -> str:
    try:
        with open("/proc/cpuinfo", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.lower().startswith("model name"):
                    return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return platform.processor() or "unknown"


def git_commit(repo_root: Path) -> str:
    try:
        proc = subprocess.run(
            ["git", "rev-parse", "HEAD"],
            cwd=repo_root,
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0:
            return proc.stdout.strip()
    except OSError:
        pass
    return "unknown"


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def collect_env(
    bin_path: Path,
    repo_root: Path,
    load: tuple[float, float, float] | None = None,
    load_source: str = "unavailable",
) -> dict:
    host_load = get_host_loadavg()
    return {
        "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "platform": platform.platform(),
        "cpu_model": cpu_model(),
        "cpu_count": os.cpu_count(),
        "loadavg": list(load) if load else None,
        "loadavg_source": load_source,
        "host_loadavg": list(host_load) if host_load else None,
        "git_commit": git_commit(repo_root),
        "binary": str(bin_path),
        "binary_sha256": sha256_file(bin_path),
        "python": platform.python_version(),
    }


def run_once(bin_path: Path, cli_args: list[str], cpu: int | None = None) -> str:
    cmd = [str(bin_path), *cli_args]
    if cpu is not None:
        taskset = shutil.which("taskset")
        if taskset:
            cmd = [taskset, "-c", str(cpu), *cmd]
        else:
            print("[WARN] taskset not found; --cpu ignored", file=sys.stderr)
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(
            f"`{' '.join(cmd)}` failed (exit {proc.returncode}):\n"
            f"{proc.stdout[-1000:]}\n{proc.stderr[-1000:]}"
        )
    return proc.stdout


def render_markdown(
    agg: dict,
    env: dict,
    quiet: dict,
    runs: int,
    load_after: float | None = None,
) -> str:
    lines = []
    lines.append("### Quiet-Machine O7/O8 Interleaved Benchmark")
    lines.append("")
    lines.append(
        f"- Scale: `{agg['scale']}`, reps: `{agg['reps']}`, warmup: `{agg['warmup']}`, "
        f"process runs: `{runs}`"
    )
    lines.append(f"- Quiet check: **{quiet['status']}** — {quiet['message']}")
    lines.append(
        f"- Load source: `{env.get('loadavg_source', 'unavailable')}` | "
        f"host loadavg (`os.getloadavg`): `{env.get('host_loadavg')}`"
    )
    if load_after is not None:
        lines.append(f"- Load average after runs: `{load_after:.2f}`")
    lines.append(f"- Git commit: `{env['git_commit']}`")
    lines.append(f"- Binary SHA256: `{env['binary_sha256']}`")
    lines.append(
        f"- Platform: `{env['platform']}` | CPU: `{env['cpu_model']}` | "
        f"CPUs: `{env['cpu_count']}`"
    )
    lines.append(f"- Timestamp (UTC): `{env['timestamp_utc']}`")
    lines.append(
        "- Wall-clock is advisory on shared machines (`genbench_gate.py --time-tol 0`); "
        "deterministic work/logical work are the hard gate."
    )
    lines.append("")
    lines.append(
        "| Query | O7 Exec (us) | O8 Exec (us) | Speedup | O7 Plan (us) | O8 Plan (us) | "
        "O7 Work | O8 Work | O7 Logical | O8 Logical | Holistic | Exact |"
    )
    lines.append(
        "| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: | :---: |"
    )
    for q in agg["queries"]:
        lines.append(
            f"| {q['id']} | {q['o7_exec_us']:.1f} | {q['o8_exec_us']:.1f} | "
            f"{q['speedup']:.2f}x | {q['o7_plan_us']:.1f} | {q['o8_plan_us']:.1f} | "
            f"{q['o7_work']} | {q['o8_work']} | {q['o7_logical']} | {q['o8_logical']} | "
            f"{'yes' if q['holistic'] else 'no'} | {'yes' if q['exact_match'] else 'no'} |"
        )
    n = len(agg["queries"])
    lines.append(
        f"| **Total** | {agg['total_o7_exec_us']:.1f} | {agg['total_o8_exec_us']:.1f} | "
        f"{agg['total_speedup']:.2f}x | {agg['total_o7_plan_us']:.1f} | "
        f"{agg['total_o8_plan_us']:.1f} | {agg['total_work']} | {agg['total_work']} | "
        f"{agg['total_logical_work']} | {agg['total_logical_work']} | "
        f"{agg['holistic']}/{n} | {'yes' if agg['exact_match'] else 'no'} |"
    )
    lines.append("")
    lines.append(
        f"- `work_equal`: **{agg['work_equal']}** | `exact_match`: **{agg['exact_match']}** | "
        f"HolisticProgram coverage: **{agg['holistic']}/{n}**"
    )
    return "\n".join(lines)


def _fake_run(o7: float, o8: float, work: int = 10, logical: int = 20) -> dict:
    return {
        "scale": 2,
        "reps": 1,
        "warmup": 0,
        "queries": [
            {
                "id": "T01",
                "o7_exec_us": o7,
                "o8_exec_us": o8,
                "speedup": o7 / o8,
                "o7_plan_us": 1.0,
                "o8_plan_us": 1.0,
                "o7_work": work,
                "o8_work": work,
                "o7_logical": logical,
                "o8_logical": logical,
                "holistic": False,
                "exact_match": True,
            }
        ],
        "total_o7_exec_us": o7,
        "total_o8_exec_us": o8,
        "total_speedup": o7 / o8,
        "total_o7_plan_us": 1.0,
        "total_o8_plan_us": 1.0,
        "work_equal": True,
    }


def self_test() -> int:
    failures: list[str] = []

    def check(name: str, cond: bool) -> None:
        if cond:
            print(f"[PASS] {name}")
        else:
            print(f"[FAIL] {name}")
            failures.append(name)

    check("median empty -> 0.0", median([]) == 0.0)
    check("median single", median([7.5]) == 7.5)
    check("median odd unsorted", median([3.0, 1.0, 2.0]) == 2.0)
    check("median even averages middle two", median([4.0, 1.0, 3.0, 2.0]) == 2.5)
    check(
        "median filters non-finite",
        median([float("nan"), 2.0, float("inf"), 4.0]) == 3.0,
    )
    check(
        "median_of_medians",
        median_of_medians([[1.0, 100.0, 3.0], [2.0, 4.0, 6.0]]) == 3.5,
    )

    check(
        "parse /proc/loadavg text",
        parse_loadavg_text("2.22 3.93 3.09 1/32 4190771") == (2.22, 3.93, 3.09),
    )
    check("parse /proc/loadavg invalid", parse_loadavg_text("garbage") is None)
    la_proc, src_proc = read_loadavg("proc")
    check(
        "read_loadavg(proc) source",
        (la_proc is not None and src_proc == "proc")
        or (la_proc is None and src_proc == "unavailable"),
    )
    la_get, src_get = read_loadavg("getloadavg")
    check(
        "read_loadavg(getloadavg) source",
        (la_get is not None and src_get == "getloadavg")
        or (la_get is None and src_get == "unavailable"),
    )

    ok, status, _ = check_quiet(1.0, 8, None, True, False)
    check("quiet low load passes", ok and status == "pass")
    ok, status, _ = check_quiet(5.0, 8, None, True, False)
    check("quiet high load fails", (not ok) and status == "fail")
    ok, status, _ = check_quiet(5.0, 8, None, True, True)
    check("allow-busy skips quiet check", ok and status == "skipped")
    ok, status, _ = check_quiet(None, 8, None, True, False)
    check("loadavg unavailable tolerated", ok and status == "unavailable")
    ok, _, _ = check_quiet(3.0, 8, 4.0, True, False)
    check("custom --max-load threshold", ok)
    check(
        "require-quiet failure exit code",
        quiet_exit_code(5.0, 8, True, False) != 0,
    )
    check(
        "allow-busy exit code",
        quiet_exit_code(5.0, 8, True, True) == 0,
    )

    sample = (
        "noise\n"
        'O8_BENCH_JSON:{"scale":2,"reps":1,"warmup":0,"queries":[],'
        '"total_o7_exec_us":0.0,"total_o8_exec_us":0.0,"total_speedup":0.0,'
        '"total_o7_plan_us":0.0,"total_o8_plan_us":0.0,"work_equal":true}\n'
    )
    parsed = parse_o8_bench_json(sample)
    check(
        "parse O8_BENCH_JSON",
        parsed["scale"] == 2 and parsed["work_equal"] is True,
    )

    runs = [_fake_run(10.0, 5.0), _fake_run(12.0, 7.0), _fake_run(8.0, 3.0)]
    agg = aggregate_runs(runs)
    check(
        "aggregate median of medians",
        agg["queries"][0]["o7_exec_us"] == 10.0
        and agg["queries"][0]["o8_exec_us"] == 5.0,
    )
    check(
        "aggregate totals are sums of per-query medians",
        agg["total_o7_exec_us"] == 10.0 and agg["total_o8_exec_us"] == 5.0,
    )
    check("aggregate work_equal", agg["work_equal"] is True)

    bad_work = copy.deepcopy(runs)
    bad_work[0]["queries"][0]["o8_work"] += 1
    try:
        aggregate_runs(bad_work)
        check("work mismatch rejected", False)
    except RuntimeError:
        check("work mismatch rejected", True)

    bad_exact = copy.deepcopy(runs)
    bad_exact[0]["queries"][0]["exact_match"] = False
    try:
        aggregate_runs(bad_exact)
        check("exact_match=false rejected", False)
    except RuntimeError:
        check("exact_match=false rejected", True)

    if failures:
        print(f"[FAIL] {len(failures)} self-test(s) failed")
        return 1
    print("[PASS] o8_bench.py self-test passed")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--bin", type=Path, default=DEFAULT_BIN)
    parser.add_argument("--scale", type=int, default=2)
    parser.add_argument("--reps", type=int, default=15)
    parser.add_argument("--warmup", type=int, default=2)
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--max-load", type=float, default=None)
    parser.add_argument(
        "--load-source",
        choices=["auto", "proc", "getloadavg"],
        default="auto",
        help="loadavg source (auto prefers container-scoped /proc/loadavg on Linux)",
    )
    parser.add_argument(
        "--require-quiet",
        action=argparse.BooleanOptionalAction,
        default=True,
        help="fail when loadavg exceeds --max-load (default: on)",
    )
    parser.add_argument(
        "--allow-busy",
        action="store_true",
        help="skip the quiet-machine check",
    )
    parser.add_argument("--cpu", type=int, default=None)
    parser.add_argument("--suite", choices=["generic", "tpch"], default="generic")
    parser.add_argument("--queries", type=str, default=None)
    parser.add_argument("--json-out", type=Path, default=None)
    parser.add_argument("--markdown-out", type=Path, default=None)
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="test median/quiet/JSON logic without invoking the binary",
    )
    args = parser.parse_args(argv)

    if args.self_test:
        return self_test()

    if not args.bin.is_file():
        print(
            f"[ERROR] binary not found: {args.bin}\n"
            "Build it first: `moon build cmd/main --target native --release`",
            file=sys.stderr,
        )
        return 2

    cpu_count = os.cpu_count() or 1
    load, load_source = read_loadavg(args.load_source)
    load1 = load[0] if load else None
    ok, status, msg = check_quiet(
        load1,
        cpu_count,
        args.max_load,
        args.require_quiet,
        args.allow_busy,
    )
    print(f"[QUIET] {status} (source={load_source}): {msg}")
    if not ok:
        print(
            "[ERROR] machine is not quiet; wait for load to drop or pass --allow-busy",
            file=sys.stderr,
        )
        return 1

    env = collect_env(args.bin, REPO_ROOT, load=load, load_source=load_source)
    cli_args = [
        "--o8-bench",
        str(args.scale),
        str(args.reps),
        str(args.warmup),
        "--suite",
        args.suite,
    ]
    if args.queries is not None:
        cli_args += ["--queries", args.queries]

    n_runs = max(1, args.runs)
    runs: list[dict] = []
    for i in range(n_runs):
        stdout = run_once(args.bin, cli_args, cpu=args.cpu)
        run = parse_o8_bench_json(stdout)
        validate_run(run)
        runs.append(run)
        print(
            f"[RUN {i + 1}/{n_runs}] total_o7_exec_us={run['total_o7_exec_us']:.1f} "
            f"total_o8_exec_us={run['total_o8_exec_us']:.1f} "
            f"work_equal={run['work_equal']}"
        )

    agg = aggregate_runs(runs)
    load_after, _ = read_loadavg(args.load_source)
    quiet = {
        "status": status,
        "message": msg,
        "threshold": quiet_threshold(cpu_count, args.max_load),
        "load1": load1,
        "load_source": load_source,
        "cpu_count": cpu_count,
    }
    md = render_markdown(
        agg,
        env,
        quiet,
        n_runs,
        load_after=load_after[0] if load_after else None,
    )
    print(md)

    if args.json_out:
        payload = {
            "environment": env,
            "quiet": quiet,
            "aggregate": agg,
            "runs": runs,
        }
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(payload, indent=2) + "\n")
        print(f"[INFO] JSON written to {args.json_out}")
    if args.markdown_out:
        args.markdown_out.parent.mkdir(parents=True, exist_ok=True)
        args.markdown_out.write_text(md + "\n")
        print(f"[INFO] Markdown written to {args.markdown_out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
