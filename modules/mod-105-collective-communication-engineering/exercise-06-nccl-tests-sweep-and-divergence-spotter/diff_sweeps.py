#!/usr/bin/env python3
"""Flag per-(op, size) busbw regressions beyond a threshold.

Usage:
    diff_sweeps.py <baseline_dir> <actual_dir> [--threshold 0.10] [--min-size 1024]

Exit code:
    0  no regressions beyond threshold
    1  regressions found
    2  usage / IO error
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import sys


def load_sweep(d: str) -> dict:
    out = {}
    for path in sorted(glob.glob(os.path.join(d, "*.json"))):
        with open(path) as fh:
            doc = json.load(fh)
        op = doc["op"]
        for p in doc["points"]:
            out[(op, int(p["size_bytes"]))] = float(p["busbw_GBps"])
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("baseline")
    ap.add_argument("actual")
    ap.add_argument(
        "--threshold",
        type=float,
        default=0.10,
        help="fractional busbw drop that counts as a regression (default 0.10)",
    )
    ap.add_argument(
        "--min-size",
        type=int,
        default=1024,
        help="ignore points below this size in bytes (default 1024)",
    )
    args = ap.parse_args()

    try:
        base = load_sweep(args.baseline)
        act = load_sweep(args.actual)
    except (OSError, json.JSONDecodeError) as e:
        print(f"error loading sweeps: {e}", file=sys.stderr)
        return 2

    regressions = []
    missing = []
    for key, b_busbw in base.items():
        if key[1] < args.min_size:
            continue
        a_busbw = act.get(key)
        if a_busbw is None:
            missing.append(key)
            continue
        if b_busbw <= 0:
            continue
        drop = (b_busbw - a_busbw) / b_busbw
        if drop >= args.threshold:
            regressions.append((key[0], key[1], b_busbw, a_busbw, drop))

    if missing:
        print(f"missing in actual: {len(missing)} points", file=sys.stderr)

    if not regressions:
        print("ok: no regressions beyond threshold")
        return 0

    regressions.sort(key=lambda r: -r[4])
    print(f"{'op':<16} {'size':>12} {'base':>10} {'actual':>10} {'drop':>8}")
    for op, size, b, a, drop in regressions:
        print(f"{op:<16} {size:>12d} {b:>10.2f} {a:>10.2f} {drop * 100:>7.1f}%")
    return 1


if __name__ == "__main__":
    sys.exit(main())
