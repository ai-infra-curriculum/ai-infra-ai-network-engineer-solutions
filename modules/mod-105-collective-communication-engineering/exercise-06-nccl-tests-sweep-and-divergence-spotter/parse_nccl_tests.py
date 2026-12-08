#!/usr/bin/env python3
"""Parse nccl-tests output into JSON points.

Row format (nccl-tests >= 2.x):
    #       size   count   type   redop   root     time  algbw  busbw #wrong     time  algbw  busbw #wrong
            bytes  elems   ...                            (out of place)                   (in place)

We take the in-place busbw (second-to-last numeric column). Banner, NCCL INFO,
and comment lines are skipped.
"""
from __future__ import annotations

import argparse
import json
import sys


def parse_line(line: str):
    s = line.strip()
    if not s or s.startswith("#") or s.startswith("NCCL") or s.startswith("["):
        return None
    toks = s.split()
    if not toks or not toks[0].isdigit():
        return None
    try:
        size = int(toks[0])
        count = int(toks[1])
    except (IndexError, ValueError):
        return None
    if len(toks) < 8:
        return None
    try:
        time_us = float(toks[-4])
        algbw = float(toks[-3])
        busbw = float(toks[-2])
    except ValueError:
        return None
    wrong = toks[-1]
    return {
        "size_bytes": size,
        "count": count,
        "time_us": time_us,
        "algbw_GBps": algbw,
        "busbw_GBps": busbw,
        "wrong": wrong,
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--op", required=True, help="collective name, e.g. all_reduce")
    args = ap.parse_args()

    points = []
    for line in sys.stdin:
        row = parse_line(line)
        if row:
            row["op"] = args.op
            points.append(row)

    json.dump({"op": args.op, "points": points}, sys.stdout, indent=2)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
