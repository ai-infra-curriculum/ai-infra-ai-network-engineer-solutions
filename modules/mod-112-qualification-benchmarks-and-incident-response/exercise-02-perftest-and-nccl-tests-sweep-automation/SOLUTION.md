# exercise-02 — `perftest` and `nccl-tests` Sweep Automation · Reference Solution

## 1. Solution overview

Burn-in (exercise-01) and ongoing qualification both need two kinds of
sweep:

- **Point-to-point** — did every pair of HCAs actually deliver line-rate
  RDMA? Driven by the OFED `perftest` suite (`ib_write_bw`, `ib_read_bw`,
  `ib_send_bw`, `ib_write_lat`).
- **Collective** — do the ranks together deliver the expected bus
  bandwidth across the DL-relevant message range? Driven by `nccl-tests`.

Both are easy to run once by hand and painful to run reliably across a
pod. This solution provides a small, dependency-light automation layer:

- A **`perftest` driver** that sweeps every intended node pair (or every
  pair in a leaf) for a chosen op, aggregates results, and flags pairs
  below a bandwidth floor.
- A **`nccl-tests` driver** that drives the standard sweep, structured
  output per op, and a baseline-diff hook.
- A **CI-usable exit code** so burn-in scripts and schedulers can treat
  a regression as a hard failure.

The mod-105/exercise-06 solution already ships `sweep.sh`,
`parse_nccl_tests.py`, and `diff_sweeps.py` for the collective half. This
exercise's deliverable extends that pattern to the `perftest` half and
wires both into a single qualification entry point.

### Scope notes

- The scripts below use only the standard library, `bash`, `mpirun`, and
  the OFED / `nccl-tests` binaries. No pandas, no Python environment
  management.
- Tool versions assumed: `perftest` ≥ 23.x, `nccl-tests` current `master`,
  NCCL ≥ 2.18. Any older `nccl-tests` tag parses the same way; the parser
  is tolerant to banner drift.
- The exercise does not re-implement NCCL env tuning (that is mod-105);
  it only drives the measurement.

## 2. Implementation

### 2.1 Design choices

| Choice | Rationale |
|---|---|
| Separate pair-sweep (perftest) and collective-sweep (nccl-tests) binaries | They fail differently; pair-sweep localises to a *link*, collective-sweep localises to a *configuration*. |
| JSON outputs, one per `(op, size, [pair])` record | Trivially diffable; no pandas; lets the baseline live in git. |
| Baseline is checked into the repo per cluster + NCCL/OFED version | Qualification is comparing to a *written* number, not the engineer's memory. |
| Pass/fail is a *fractional* drop from baseline, not an absolute bandwidth | Lets the same thresholds work across cluster generations. |
| Pair-sweep runs the full intra-leaf mesh and a sampled inter-leaf set | Full-mesh at 128+ nodes is O(N²) and wasteful; pathological uplinks still show up in the sample. |
| `exit 1` on regression | Burn-in and CI can treat the sweep as a gate. |

### 2.2 Directory layout

```
qualification/
├── sweep-pairs.sh            # perftest pair-sweep driver
├── parse_perftest.py         # perftest text → JSON
├── sweep-nccl.sh             # nccl-tests driver (thin wrapper around mod-105/ex-06)
├── parse_nccl_tests.py       # (reuses mod-105/exercise-06)
├── diff_sweeps.py            # (reuses mod-105/exercise-06)
├── diff_pairs.py             # perftest baseline diff
├── qualify.sh                # top-level entry: runs both sweeps + diffs
└── baseline/
    ├── pairs/<op>.json
    └── nccl/<op>.json
```

The nccl-tests half of this directory is the same tooling shipped in
`modules/mod-105-collective-communication-engineering/exercise-06-nccl-tests-sweep-and-divergence-spotter/`.
This exercise does not duplicate those scripts; `qualify.sh` invokes them.

### 2.3 `sweep-pairs.sh` — perftest pair-sweep driver

```bash
#!/usr/bin/env bash
# Pair-sweep: run perftest between every intended pair, collect JSON.
# Usage:
#   ./sweep-pairs.sh <out_dir> <pairs_file> [op]
#
# <pairs_file> is one line per pair:  host_a,hca_a,gid_idx_a  host_b,hca_b,gid_idx_b
# Example line:
#   gpu001,mlx5_0,3   gpu002,mlx5_0,3
#
# op defaults to ib_write_bw; supported: ib_write_bw, ib_read_bw,
# ib_send_bw, ib_write_lat.
set -euo pipefail

OUT_DIR="${1:?out_dir required}"
PAIRS_FILE="${2:?pairs file required}"
OP="${3:-ib_write_bw}"

# Message-size grid in bytes. Powers of two from 1 KiB to 16 MiB covers
# both small-message latency and large-message bandwidth regimes.
SIZES=(1024 4096 16384 65536 262144 1048576 4194304 16777216)

# Common perftest flags: duration-based measurement, minimal warm-up noise.
PERFTEST_FLAGS=(--report_gbits -D 5 -F)

mkdir -p "${OUT_DIR}"

# Resolve the SSH command once. Allow override for sites that require a
# custom SSH config / jump host.
SSH="${SSH:-ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new}"

json_point() {
    # json_point <pair_id> <size> <bw_gbps> <lat_us>
    printf '{"pair":"%s","size":%s,"bw_gbps":%s,"lat_us":%s}\n' "$@"
}

run_one_pair() {
    local server="$1" server_hca="$2" server_gid="$3"
    local client="$1" client_hca="$2" client_gid="$3"   # dummy, overwritten below
    client="$4"; client_hca="$5"; client_gid="$6"
    local size="$7" op="$8"

    # Start server; it exits after client finishes one round.
    ${SSH} "${server}" "${op} -d ${server_hca} -x ${server_gid} \
                        -s ${size} ${PERFTEST_FLAGS[*]}" \
        > "${OUT_DIR}/.srv.log" 2>&1 &
    local srv_pid=$!
    sleep 1

    local out
    out=$(${SSH} "${client}" "${op} -d ${client_hca} -x ${client_gid} \
                              -s ${size} ${PERFTEST_FLAGS[*]} ${server}" \
          2> "${OUT_DIR}/.cli.err") || true

    wait "${srv_pid}" || true

    echo "${out}" | python3 "$(dirname "$0")/parse_perftest.py" \
        --op "${op}" --size "${size}" \
        --pair "${server}:${server_hca}--${client}:${client_hca}"
}

: > "${OUT_DIR}/${OP}.jsonl"

while read -r left right; do
    [[ -z "${left}" || "${left}" =~ ^# ]] && continue
    IFS=',' read -r sh shca sgid <<< "${left}"
    IFS=',' read -r ch chca cgid <<< "${right}"
    for size in "${SIZES[@]}"; do
        run_one_pair "${sh}" "${shca}" "${sgid}" \
                     "${ch}" "${chca}" "${cgid}" \
                     "${size}" "${OP}" \
            >> "${OUT_DIR}/${OP}.jsonl"
    done
done < "${PAIRS_FILE}"

echo "wrote ${OUT_DIR}/${OP}.jsonl"
```

Design notes:

- `--report_gbits` fixes the unit, `-D 5` runs each point for five seconds
  (not iteration-count-based, which under-measures small messages),
  `-F` disables CPU-frequency warnings so the driver output stays
  machine-parseable.
- JSON-lines output (`.jsonl`) keeps every point independent — a crashed
  pair does not corrupt the file.
- `gid_idx` is explicit per pair because RoCE deployments regularly have
  multiple GIDs per HCA and the correct index is site-specific. Letting
  the driver pick the wrong GID silently is the single most common cause
  of "ib_write_bw works for me but not for them".

### 2.4 `parse_perftest.py` — text → JSON

```python
#!/usr/bin/env python3
"""Parse perftest (ib_write_bw / ib_read_bw / ib_send_bw / ib_write_lat) output.

Bandwidth table (bw tools):
  #bytes     #iterations    BW peak[Gb/sec]    BW average[Gb/sec]   MsgRate[Mpps]
Latency table (lat tools):
  #bytes     #iterations    t_min[usec]    t_max[usec]    t_typical[usec]   t_avg[usec]  ...
"""
from __future__ import annotations
import argparse, json, re, sys


def parse_rows(text: str):
    rows = []
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith("#") or s.startswith("-") or s.startswith("*"):
            continue
        toks = s.split()
        if not toks[0].isdigit():
            continue
        rows.append(toks)
    return rows


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--op", required=True)
    ap.add_argument("--size", required=True, type=int)
    ap.add_argument("--pair", required=True)
    args = ap.parse_args()

    text = sys.stdin.read()
    rows = parse_rows(text)
    bw_gbps = None
    lat_us = None

    if rows:
        toks = rows[-1]
        try:
            if "lat" in args.op:
                # typical latency column (index 4 for the common perftest layout)
                lat_us = float(toks[4])
            else:
                # average bandwidth column (index 3 for the common layout)
                bw_gbps = float(toks[3])
        except (IndexError, ValueError):
            pass

    out = {
        "op": args.op,
        "pair": args.pair,
        "size": args.size,
        "bw_gbps": bw_gbps,
        "lat_us": lat_us,
    }
    json.dump(out, sys.stdout)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
```

### 2.5 `diff_pairs.py` — baseline diff for pair sweeps

```python
#!/usr/bin/env python3
"""Flag per-(pair, op, size) bandwidth regressions beyond a threshold.

Usage:
    diff_pairs.py <baseline_jsonl> <actual_jsonl> [--threshold 0.10]

Exit code:
    0  no regressions beyond threshold
    1  regressions found
    2  usage / IO error
"""
from __future__ import annotations
import argparse, json, sys


def load(path: str) -> dict:
    out = {}
    with open(path) as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            rec = json.loads(line)
            key = (rec["pair"], rec["op"], int(rec["size"]))
            out[key] = rec.get("bw_gbps")
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("baseline")
    ap.add_argument("actual")
    ap.add_argument("--threshold", type=float, default=0.10)
    args = ap.parse_args()

    try:
        base = load(args.baseline)
        act = load(args.actual)
    except (OSError, json.JSONDecodeError) as e:
        print(f"error loading sweeps: {e}", file=sys.stderr)
        return 2

    regressions = []
    missing = []
    for key, b_bw in base.items():
        if b_bw is None or b_bw <= 0:
            continue
        a_bw = act.get(key)
        if a_bw is None:
            missing.append(key)
            continue
        drop = (b_bw - a_bw) / b_bw
        if drop >= args.threshold:
            regressions.append((key, b_bw, a_bw, drop))

    if missing:
        print(f"missing in actual: {len(missing)} points", file=sys.stderr)

    if not regressions:
        print("ok: no regressions beyond threshold")
        return 0

    regressions.sort(key=lambda r: -r[3])
    print(f"{'pair':<60} {'op':<14} {'size':>10} {'base':>8} {'act':>8} {'drop':>7}")
    for (pair, op, size), b, a, drop in regressions:
        print(f"{pair:<60} {op:<14} {size:>10d} {b:>8.2f} {a:>8.2f} {drop*100:>6.1f}%")
    return 1


if __name__ == "__main__":
    sys.exit(main())
```

### 2.6 `qualify.sh` — top-level gate

```bash
#!/usr/bin/env bash
# qualify.sh: full qualification sweep (pairs + collectives) vs baseline.
# Usage:
#   ./qualify.sh <out_dir> <pairs_file> <hostfile> <np>
#
# Returns:
#   0  all sweeps passed vs baseline
#   1  one or more regressions
set -euo pipefail

OUT="${1:?out dir}"
PAIRS="${2:?pairs file}"
HOSTFILE="${3:?hostfile}"
NP="${4:?np}"

BASELINE_PAIRS="${BASELINE_PAIRS:-$(dirname "$0")/baseline/pairs}"
BASELINE_NCCL="${BASELINE_NCCL:-$(dirname "$0")/baseline/nccl}"

mkdir -p "${OUT}/pairs" "${OUT}/nccl"

HERE="$(dirname "$0")"

# Pair sweep — point-to-point.
"${HERE}/sweep-pairs.sh" "${OUT}/pairs" "${PAIRS}" ib_write_bw
"${HERE}/sweep-pairs.sh" "${OUT}/pairs" "${PAIRS}" ib_read_bw

# Collective sweep — nccl-tests.
HOSTFILE="${HOSTFILE}" "${HERE}/sweep-nccl.sh" "${OUT}/nccl" "${NP}"

rc=0
"${HERE}/diff_pairs.py"  "${BASELINE_PAIRS}/ib_write_bw.jsonl" \
                         "${OUT}/pairs/ib_write_bw.jsonl"   || rc=1
"${HERE}/diff_pairs.py"  "${BASELINE_PAIRS}/ib_read_bw.jsonl"  \
                         "${OUT}/pairs/ib_read_bw.jsonl"    || rc=1
"${HERE}/diff_sweeps.py" "${BASELINE_NCCL}" "${OUT}/nccl"   || rc=1

exit "${rc}"
```

`sweep-nccl.sh` is a thin wrapper around the mod-105/exercise-06 driver
that passes through `HOSTFILE` and `NP`; its body is a single
`exec ../../../mod-105-collective-communication-engineering/exercise-06-nccl-tests-sweep-and-divergence-spotter/sweep.sh "$@"`
or the equivalent explicit path for the deployed layout. Keep the driver
in one place; do not fork it.

### 2.7 Building the pair list

The pair file is produced from the design doc, not hand-authored:

```bash
# intra-leaf: every pair of nodes attached to leaf-01
awk '$2 == "leaf01" { print $1 }' nodes.leaves.csv \
  | awk 'NR==FNR { a[NR]=$0; n=NR; next } END {
      for (i=1; i<=n; i++) for (j=i+1; j<=n; j++)
        print a[i]",mlx5_0,3",a[j]",mlx5_0,3" }'
```

Repeat per leaf (write to one file per leaf, concatenate). For the
sampled inter-leaf set, pick ≥ 2 pairs per leaf→leaf relationship so a
single node's defect does not hide a leaf-level problem.

## 3. Validation steps

- `python3 -m py_compile parse_perftest.py diff_pairs.py` lints the
  scripts.
- Parser unit check: pipe a captured `ib_write_bw` output through
  `parse_perftest.py --op ib_write_bw --size 1048576 --pair x--y` and
  confirm one JSON object with a plausible `bw_gbps` is emitted.
- End-to-end on a two-node lab:
  - Capture `baseline/pairs/ib_write_bw.jsonl` once.
  - Re-run with no changes; `diff_pairs.py baseline actual` should return
    0.
  - Mutate one `bw_gbps` in `actual` by 0.5×; the diff should exit 1 and
    print the regressed row.
- Negative test on the fabric: on a lab link, force the port to a lower
  rate (`ibportstate … speed=4`) and re-run; expect the specific pair to
  show up with an ≈50% regression.
- CI wiring: a scheduled `qualify.sh` job runs nightly against the same
  pair file and hostfile; PagerDuty fires on a non-zero exit. The first
  night after driver upgrades, re-baseline deliberately rather than
  paging.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|---|---|---|
| Separate pair-sweep and collective-sweep drivers | 10% | Both exist and are callable independently. |
| Pair-sweep covers at least `ib_write_bw` and `ib_read_bw` | 10% | Both runs produce JSONL per op. |
| Message-size grid covers the DL-relevant range | 10% | ≥ 6 sizes from ≤ 4 KiB to ≥ 4 MiB. |
| GID index / HCA pinning explicit per pair | 10% | The pairs file is the authoritative place these live. |
| Output is machine-parseable (JSON/JSONL) | 10% | A grep is not a "diff". |
| Baseline is committed per cluster + driver version | 10% | Explicit storage/versioning plan. |
| Regression check uses fractional thresholds | 10% | Not absolute GB/s; cluster-portable. |
| Top-level `qualify.sh` exits non-zero on regression | 10% | CI-usable. |
| Pair list is generated from the design, not hand-authored | 10% | Reproducible; large pods are not hand-editable. |
| References official `perftest` + `nccl-tests` docs | 10% | Links present. |

Pass bar: ≥ 70% total *and* machine-parseable output + CI-usable exit
both scored.

## 5. Common mistakes

- **Running `ib_write_bw` without `-D` (duration-based mode).** The
  default iteration count is tiny; small-message points finish before
  warm-up ends, which under-reports bandwidth and makes diffs noisy.
- **Omitting the GID index on RoCE.** The default GID is often an IPv4
  address where traffic will not route; the driver finds *a* path and
  the result is ~10% of line rate. Make `gid_idx` mandatory in the
  pairs file.
- **Mixing `--report_gbits` and the default MB/s output in the same
  baseline.** The diff is nonsense. Lock the unit in the driver.
- **Running full N×N on a large pod.** A 128-node mesh is 8128 pairs; at
  5 s per size × 8 sizes that is nine hours per op. Intra-leaf full +
  inter-leaf sample is sufficient for burn-in; nightly CI should sample
  only.
- **Treating one slow pair as a link fault.** A slow pair plus clean
  counters on both HCAs almost always means the wrong GID or the wrong
  HCA pin. Check the pair file first.
- **Rebaselining to make the test pass.** A regression is the signal;
  silencing it by overwriting the baseline costs you the next real
  regression. Baseline bumps only after a deliberate change to the
  cluster, with a commit message explaining why.
- **Running `nccl-tests` as root through `mpirun`.** Some `mpirun`
  builds refuse to run as root; the usual error message does not
  mention root, and learners chase phantom NCCL bugs. Document the user
  context in the driver.
- **Not separating "missing" from "regressed" in the diff.** A pair
  absent from the actual run is a different failure (host down?) from a
  slow pair; the printed output must distinguish them.

## 6. References

- Linux RDMA `perftest` repository (`ib_write_bw`, `ib_read_bw`,
  `ib_send_bw`, `ib_write_lat`) — official source for flags and output
  format:
  <https://github.com/linux-rdma/perftest>
- NVIDIA / Mellanox OFED command reference (`perftest` usage in the
  OFED context, GID indexing, link diagnostics):
  <https://docs.nvidia.com/networking/display/mlnxofedv23010508/ofed+command+reference>
- NVIDIA `nccl-tests` repository (sweep methodology, `busbw` vs
  `algbw`):
  <https://github.com/NVIDIA/nccl-tests>
- NVIDIA NCCL User Guide — Environment Variables (`NCCL_IB_HCA`,
  `NCCL_IB_GID_INDEX`, `NCCL_SOCKET_IFNAME`) used by the collective
  sweep:
  <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html>
- InfiniBand Trade Association — port rate / counter semantics (for
  interpreting `ibportstate` and `perftest` output):
  <https://www.infinibandta.org/ibta-specifications-download/>
- RoCEv2 GID selection — DSCP/PCP mapping and GID index behaviour,
  official Mellanox doc:
  <https://docs.nvidia.com/networking/display/mlnxofedv23010508/rdma+over+converged+ethernet+%28roce%29>

<!-- Source-policy note: the module-level approved sources (OWASP ML Top
10, MITRE ATLAS, NIST AI RMF) govern AI system risk and do not cover
microbenchmark tooling. Official documentation from the `linux-rdma`
project (perftest), NVIDIA (NCCL, nccl-tests, OFED), and the IBTA is the
authoritative source for this topic and is used throughout. -->
