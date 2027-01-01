#!/usr/bin/env python3
"""Exercise the release CLI as a subprocess, including CSV wire format and exit codes."""

from __future__ import annotations

import argparse
import csv
import io
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
HOSTS = {
    "native": ([], "exe"),
    "js": (["node"], "js"),
    "wasm": (["moonrun"], "wasm"),
    "wasm-gc": (["moonrun"], "wasm"),
}


def invoke(target: str, *args: str, code: int = 0, stdin: str = "") -> str:
    host, ext = HOSTS[target]
    binary = ROOT / "_build" / target / "release" / "build" / "cmd" / "main" / f"main.{ext}"
    if not binary.is_file():
        raise SystemExit(f"Missing {binary}. Build with moon build cmd/main --target all --release")
    proc = subprocess.run(
        [*host, str(binary), *args], input=stdin.encode(), capture_output=True, timeout=20
    )
    assert proc.returncode == code, (target, args, proc.returncode, proc.stderr[:256])
    # MoonBit's eprintln currently uses stdout on wasm-gc.
    if code and target != "wasm-gc":
        assert not proc.stdout, (target, args, proc.stdout[:256])
        return proc.stderr.decode()
    assert not proc.stderr, (target, args, proc.stderr[:256])
    return proc.stdout.decode()


def check_query(target: str) -> None:
    setup = """CREATE TABLE items(id INT, label TEXT);
INSERT INTO items VALUES (2, '中文🚀'), (1, 'a,b'), (3, 'say"hi'), (4, 'a\r\nb');"""
    output = invoke(target, "query", "--csv", "--setup", setup,
                    "SELECT id AS x, label AS x FROM items ORDER BY id")
    rows = list(csv.reader(io.StringIO(output, newline=""), strict=True))
    assert rows == [
        ["x", "x"], ["1", "a,b"], ["2", "中文🚀"], ["3", 'say"hi'], ["4", "a\r\nb"]
    ], (target, rows)
    output = invoke(target, "query", "--csv",
                    "SELECT NULL AS a, '' AS b, 'NULL' AS c, 1.23456789 AS f")
    assert output == 'a,b,c,f\nNULL,"","NULL",1.23456789\n', (target, output)
    assert invoke(target, "query", "--csv", "SELECT 1 AS x WHERE FALSE") == "x\n"
    compound = ("WITH t(x) AS (SELECT NULL UNION ALL SELECT 2 UNION ALL SELECT NULL) "
                "SELECT x AS item FROM t UNION SELECT 1 AS other ORDER BY item LIMIT 2 OFFSET 1")
    assert invoke(target, "query", "--csv", compound) == "item\n2\nNULL\n"
    assert "ExecError: Division by zero" in invoke(
        target, "query", "--csv", "SELECT 1 UNION ALL SELECT 1 / 0", code=1
    )
    for args in [(), ("--csv",), ("--csv", "--setup"), ("--csv", "SELECT 1", "extra")]:
        assert "Usage:" in invoke(target, "query", *args, code=2)
    assert "BindError" in invoke(target, "query", "--csv", "SELECT * FROM missing", code=1)
    assert "ParseError" in invoke(target, "query", "--csv", "SELECT 1; SELECT 2", code=1)
    data = json.loads(invoke(target, "--conformance", "1", "O7",
                             "SELECT 42 AS x, 0.0000001 AS small, 1.23456789 AS f"))
    assert data == {"ok": True, "columns": ["x", "small", "f"], "rows": [[42, 1e-7, 1.23456789]]}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--targets", nargs="+", choices=HOSTS, default=list(HOSTS))
    for target in parser.parse_args().targets:
        check_query(target)
        print(f"{target}: CSV, errors and JSON protocol passed")


if __name__ == "__main__":
    main()
