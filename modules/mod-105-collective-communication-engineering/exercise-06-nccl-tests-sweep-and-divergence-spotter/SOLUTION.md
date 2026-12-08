# exercise-06 — nccl-tests Sweep and Divergence Spotter · Reference Solution

## 1. Solution overview

Qualifying a GPU cluster means: run `nccl-tests` across the full message-size
range on every combination of nodes and collectives you care about, store the
results, and detect when one run diverges from the baseline — either because
the fabric degraded or because a NCCL/driver change moved the curve.

This solution provides a small, dependency-light set of scripts that:

1. **Sweep** — runs `nccl-tests` binaries across the standard DL message-size
   range and emits structured JSON.
2. **Parse** — turns each sweep into a pandas-free tidy table on stdin/stdout.
3. **Compare** — compares a new sweep against a committed baseline and flags
   points where `busbw` (bus bandwidth) drops below a configurable threshold.

Artefacts in this directory (listed inline below, drop into files when the
solution is applied):

- `sweep.sh` — launches the sweep.
- `parse_nccl_tests.py` — parses the text output of `nccl-tests` binaries into
  one JSON object per `(op, size)` point.
- `diff_sweeps.py` — compares two parsed sweeps and prints regressions.
- `baseline.example.json` — placeholder; a real baseline is captured per
  cluster + per NCCL version.

## 2. Implementation

### 2.1 Design choices

| Choice | Rationale |
|---|---|
| Sweep sizes `-b 8 -e 4G -f 2` | 8 B → 4 GiB, factor-of-2 steps; covers both LL/Tree-small and Simple/Ring-large regimes and is the canonical `nccl-tests` command in the project README. |
| Collectives: all_reduce, all_gather, reduce_scatter, broadcast, alltoall | Match the DL critical path and send/recv. Easy to extend. |
| Metric: `busbw` (bus bandwidth) | Already corrected for the algorithm's inherent traffic multiplier, so comparable across collectives and sizes. |
| JSON output per point | Diffable with simple tools; no pandas required. |
| Divergence threshold defined as *percent drop in busbw at the same (op, size)* | Compares like-with-like; absolute GB/s thresholds cannot be reused across clusters. |
| Separate "spec" and "actual" files | So the baseline can be reviewed and committed in git. |

### 2.2 `sweep.sh`

```sh
#!/usr/bin/env bash
# Run a standard nccl-tests sweep and write one JSON file per op.
# Usage: ./sweep.sh <out_dir> <np> [extra mpirun args...]
#
# Env (override as needed):
#   NCCL_TESTS_HOME   path to built nccl-tests binaries (default: /opt/nccl-tests)
#   HOSTFILE          mpirun hostfile for multi-node runs
#   GPUS_PER_NODE     passed to nccl-tests via -g (default: 8)
#   MIN_BYTES / MAX_BYTES / STEP_FACTOR  sweep range (default: 8 / 4G / 2)
set -euo pipefail

OUT_DIR="${1:?out_dir required}"
NP="${2:?np required}"
shift 2

NCCL_TESTS_HOME="${NCCL_TESTS_HOME:-/opt/nccl-tests}"
GPUS_PER_NODE="${GPUS_PER_NODE:-8}"
MIN_BYTES="${MIN_BYTES:-8}"
MAX_BYTES="${MAX_BYTES:-4G}"
STEP_FACTOR="${STEP_FACTOR:-2}"

mkdir -p "${OUT_DIR}"

export NCCL_DEBUG=WARN

OPS=(all_reduce all_gather reduce_scatter broadcast alltoall)

for op in "${OPS[@]}"; do
    bin="${NCCL_TESTS_HOME}/build/${op}_perf"
    if [[ ! -x "${bin}" ]]; then
        echo "skip ${op}: ${bin} not found" >&2
        continue
    fi
    echo "=== ${op} ==="
    mpirun -np "${NP}" \
           ${HOSTFILE:+--hostfile "${HOSTFILE}"} \
           "$@" \
           "${bin}" -b "${MIN_BYTES}" -e "${MAX_BYTES}" \
                    -f "${STEP_FACTOR}" -g "${GPUS_PER_NODE}" \
           | tee "${OUT_DIR}/${op}.txt" \
           | python3 "$(dirname "$0")/parse_nccl_tests.py" --op "${op}" \
           > "${OUT_DIR}/${op}.json"
done

echo "wrote JSON sweeps to ${OUT_DIR}"
```

### 2.3 `parse_nccl_tests.py`

`nccl-tests` prints a human table with a well-known shape. The script reads
stdin, tolerates banner lines and NCCL INFO interleaving, and emits one JSON
object per data row.

```python
#!/usr/bin/env python3
"""Parse nccl-tests output into JSON points.

Row format (nccl-tests >= 2.x):
    #       size         count      type   redop    root     time   algbw   busbw #wrong     time   algbw   busbw #wrong
            size in B    count      ...                       (out of place)                      (in place)

We take the in-place `busbw` column, which is the final numeric column.
Fields with '#wrong' as text and headers are skipped.
"""
from __future__ import annotations
import argparse, json, re, sys

NUM_RE = re.compile(r"-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?")


def parse_line(line: str):
    # Skip banners and NCCL INFO / comments.
    s = line.strip()
    if not s or s.startswith("#") or s.startswith("NCCL") or s.startswith("["):
        return None
    toks = s.split()
    # A data row starts with an integer byte count.
    if not toks or not toks[0].isdigit():
        return None
    try:
        size = int(toks[0])
        count = int(toks[1])
    except (IndexError, ValueError):
        return None
    # The last 4 tokens are the in-place block: time, algbw, busbw, #wrong.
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
```

### 2.4 `diff_sweeps.py`

Compares an *actual* sweep directory against a *baseline* and flags
regressions. Uses only the standard library.

```python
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
import argparse, glob, json, os, sys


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
    ap.add_argument("--threshold", type=float, default=0.10,
                    help="fractional busbw drop that counts as a regression (default 0.10)")
    ap.add_argument("--min-size", type=int, default=1024,
                    help="ignore points below this size in bytes (default 1024)")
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
        print(f"{op:<16} {size:>12d} {b:>10.2f} {a:>10.2f} {drop*100:>7.1f}%")
    return 1


if __name__ == "__main__":
    sys.exit(main())
```

### 2.5 Operational workflow

1. **Capture a baseline** on a known-good cluster state after a NCCL / driver
   upgrade: `./sweep.sh baseline/ 64 --hostfile /etc/hosts.nccl`. Review and
   commit `baseline/*.json`.
2. **Qualification run** after a change (new node, new switch firmware, new
   topology file): `./sweep.sh actual/ 64 --hostfile /etc/hosts.nccl`.
3. **Compare**: `./diff_sweeps.py baseline/ actual/ --threshold 0.10`. Non-zero
   exit fails CI/qualification.
4. **Investigate flagged points**: cross-reference with exercise-03's fault
   tree (counters, NCCL INFO algo/proto, per-NIC errors).

### 2.6 Extension hooks

- Add `--per-pair` to `sweep.sh` to run a 2-rank sweep between every pair
  of nodes; this localises faults to a specific link.
- Have `diff_sweeps.py` emit JSON for a dashboard; keep the human text as
  default output.
- Record `NCCL_TOPO_DUMP_FILE` alongside each sweep so an unexplained
  regression can be compared to a topology change.

## 3. Validation steps

- Lint: `python3 -m py_compile parse_nccl_tests.py diff_sweeps.py`.
- Parser unit check: feed the script a known `nccl-tests` output file via
  stdin and confirm every data row in the file produces one JSON point.
- End-to-end on a single node: `WORLD_SIZE=8 ./sweep.sh out1/ 8`, then
  `cp -r out1/ out2/` and run `./diff_sweeps.py out1/ out2/` — expect zero
  regressions.
- Negative test: multiply one `busbw_GBps` in `out2/all_reduce.json` by 0.5
  and re-run the diff — expect a regression line listing the mutated size.
- Integration: after deliberately introducing a slow link (e.g., shutting
  one HCA port for the duration of the sweep on a lab cluster), confirm the
  regression shows up near the max-size point for `all_reduce`.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|---|---|---|
| Sweep covers the DL-relevant size range and collectives | 15% | 8B → 4GiB, factor-of-2, all_reduce + at least 2 others. |
| Output is machine-parseable, not just human text | 15% | JSON per op or equivalent structured format. |
| Baseline is committed per cluster + NCCL version | 10% | Explicit storage/versioning plan. |
| Divergence check uses busbw ratios, not absolute values | 10% | Threshold is fractional. |
| Parser tolerates NCCL INFO interleaving / banners | 10% | Negative lines filtered. |
| Integrates into qualification CI (non-zero exit on regression) | 10% | `diff_sweeps.py` returns 1 on failure. |
| Documents a plan to localise regressions to a node/link | 15% | Per-pair sweep hook or equivalent. |
| References the official `nccl-tests` project | 15% | Link present; usage flags match the repo. |

## 5. Common mistakes

- Comparing `algbw` across collectives — it is not normalised by the traffic
  multiplier. Use `busbw`.
- Running only one message size and calling it a sweep. The whole point of
  this exercise is that the *shape* of the curve catches problems a single
  point hides.
- Checking in a baseline from a different NCCL version. Tuner changes move
  crossover points; a stale baseline makes `diff_sweeps.py` noisy.
- Letting `NCCL_DEBUG=INFO` into the sweep output and then failing to filter
  it. The parser above tolerates it, but keep logs sliced to WARN for the
  sweep itself and save INFO logs separately for diagnosis.
- Using `-n 1` (one iteration) for short sweeps. Short iterations hide warm-up
  effects; the defaults in `nccl-tests` are tuned for stable measurement.
- Treating a single regression as a hardware fault. First rerun the sweep —
  transient fabric events are common and the signal here is a *persistent*
  drop in the same (op, size) point.

## 6. References

- NVIDIA `nccl-tests` repository (performance tests, sweep flags, metric
  definitions):
  https://github.com/NVIDIA/nccl-tests
- NVIDIA NCCL User Guide — Environment Variables (for sweep-time env):
  https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html
- NVIDIA NCCL User Guide — Using NCCL (algbw vs. busbw in context):
  https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/usage/communicators.html
- Python standard library (used by the scripts): https://docs.python.org/3/
