#!/usr/bin/env python3
"""Compare every legal pair of window bound categories with SQLite and O0."""

from __future__ import annotations

import argparse
from itertools import product
from pathlib import Path
import sqlite3
import sys
from typing import Iterator

import sqlite_conformance as sc


SETUP = """
CREATE TABLE w(id INT, k FLOAT, v INT, grp TEXT);
INSERT INTO w VALUES
  (1,-3.0,2,NULL),(2,-2.5,3,'b'),(3,-2.5,4,'b'),(4,0.0,5,'a'),
  (5,0.1,NULL,'c'),(6,0.2,7,'b'),(7,0.3,8,NULL),(8,0.4,10,'c'),
  (9,1.0,11,'a'),(10,3.0,-4,NULL),(11,NULL,13,'b'),(12,NULL,2,'b');
"""


def frames() -> Iterator[str]:
    # 32 already exceeds this partition. SQLite 3.45.1 can spend work linear
    # in a FOLLOWING offset. Exercise INT32_MAX separately in MoonBit tests.
    for unit, offsets in (
        ("ROWS", [0, 1, 2, 32]),
        ("RANGE", [0, 0.1, 0.5, 1, 3, 9]),
    ):
        bounds = [
            ["UNBOUNDED PRECEDING"],
            [f"{n} PRECEDING" for n in offsets],
            ["CURRENT ROW"],
            [f"{n} FOLLOWING" for n in offsets],
            ["UNBOUNDED FOLLOWING"],
        ]
        for i, starts in enumerate(bounds[:-1]):
            for ends in bounds[max(i, 1):]:
                for start, end in product(starts, ends):
                    yield f"{unit} BETWEEN {start} AND {end}"


def query(order: str, frame: str) -> str:
    over = f"OVER (ORDER BY {order} {frame})"
    return (
        f"SELECT id, COUNT(*) {over}, SUM(v) {over}, AVG(v) {over} "
        "FROM w ORDER BY id"
    )


def reverse_range(frame: str) -> str:
    """Reverse both bounds when reversing the window ordering."""
    def flip(bound: str) -> str:
        if bound == "CURRENT ROW":
            return bound
        value, side = bound.split()
        return value + (" FOLLOWING" if side == "PRECEDING" else " PRECEDING")

    lo, hi = frame.removeprefix("RANGE BETWEEN ").split(" AND ")
    return f"RANGE BETWEEN {flip(hi)} AND {flip(lo)}"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin", type=Path, default=sc.resolve_default_binary(Path(__file__).resolve().parents[1]))
    parser.add_argument("--levels", default="O0,O7,O8", help="Comma-separated tiers. O0 always runs first.")
    args = parser.parse_args()
    levels = dict.fromkeys(["O0", *(s.strip() for s in args.levels.split(",") if s.strip())])
    queries = []
    expected = []
    db = sqlite3.connect(":memory:")
    try:
        db.executescript(SETUP)
        for frame, key, direction in product(frames(), ["k", "grp"], ["ASC", "DESC"]):
            order = f"{key} {direction}"
            nulls = "NULLS LAST" if direction == "ASC" else "NULLS FIRST"
            queries.append(query(order, frame))
            oracle_frame = frame
            # Older SQLite uses subtraction for descending RANGE offsets.
            # Reverse the same frame for these order-independent aggregates
            # so both directions follow SQLite's documented addition rules.
            if (
                sqlite3.sqlite_version_info < (3, 55, 0)
                and order == "k DESC" and frame.startswith("RANGE ")
                and "." in frame
            ):
                order, nulls = "k ASC", "NULLS LAST"
                oracle_frame = reverse_range(frame)
            expected.append(sc.run_sqlite_query(db, query(f"{order} {nulls}", oracle_frame)))
    finally:
        db.close()

    baseline = None
    for level in levels:
        results = sc.run_sqlopt_conformance_batch(args.bin.resolve(), 1, level, SETUP, queries, 48)
        for i, result in enumerate(results):
            ok, _, detail = sc.results_equal(expected[i], result, ordered=True)
            if not ok:
                print(f"{level} vs SQLite {sqlite3.sqlite_version}: {detail}\n{queries[i]}", file=sys.stderr)
                return 1
            if baseline is not None and result.rows != baseline[i].rows:
                print(f"{level} vs O0: unequal rows\n{queries[i]}", file=sys.stderr)
                return 1
        if level == "O0":
            baseline = results
        print(f"Window frames {level}: {len(results)}/{len(queries)} passed (SQLite {sqlite3.sqlite_version})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
