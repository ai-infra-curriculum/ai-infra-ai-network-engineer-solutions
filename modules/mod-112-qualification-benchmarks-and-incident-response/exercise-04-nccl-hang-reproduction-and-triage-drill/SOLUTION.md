# exercise-04 — NCCL Hang Reproduction and Triage Drill · Reference Solution

## 1. Solution overview

A production NCCL hang is usually a one-shot event: the job is killed,
the logs go stale, and the next identical run completes fine. The
engineer who inherits the ticket spends more time trying to *reproduce*
the hang than to triage it. This drill produces a repeatable protocol:

- a **reproduction harness** that captures enough state during the next
  run that the hang, when it reappears, has a complete evidence set;
- a **triage path** that walks from the captured state to a root-cause
  class;
- a **minimal reproducer** builder that, given an observed hang,
  produces the smallest NCCL-only program that still exhibits it, so
  the problem can be handed to the right owner (framework / NCCL /
  fabric / driver).

This exercise is a focused drill on *reproduction*. End-to-end
diagnosis (the fault tree, env-var toolkit, and worked example) is the
subject of
`mod-105-collective-communication-engineering/exercise-03-nccl-hang-end-to-end-diagnosis-drill`.
This solution references that fault tree rather than duplicating it.

### Why reproduction matters

Three facts dominate NCCL hang reports:

1. The hang is often not deterministic across runs; a 1-in-N ratio is
   common.
2. Logs that would reveal the hang (NCCL `GRAPH`, `NET`, `TUNING`
   subsystems; PyTorch flight recorder; per-rank Python stacks) must be
   enabled *before* the hang starts.
3. The real root cause is usually a layer the symptom does not point
   at: a stuck NCCL collective often traces back to a dataloader stall
   on one rank, a flapping HCA port, or a framework-level branch that
   calls a collective on some ranks but not others.

Fixing the triage path to *collect the right evidence on every run*,
whether or not it hangs, turns a one-shot incident into a reproducible
one.

## 2. Implementation

### 2.1 The reproduction harness

The harness is a sidecar that runs alongside the training job and whose
job is to make the next hang debuggable even if it only hangs once in
twenty attempts.

#### 2.1.1 Environment baseline (always on)

Set on every rank for every run on the cluster — not just when a hang
is reported:

```bash
# NCCL — verbose enough to trace init + first collective but quiet in
# steady state.
export NCCL_DEBUG=INFO
export NCCL_DEBUG_SUBSYS=INIT,GRAPH,NET,TUNING,ENV
export NCCL_DEBUG_FILE=/var/log/nccl/${SLURM_JOB_ID}-rank${SLURM_PROCID}.log

# PyTorch — enables watchdog timeout AND the flight recorder (NCCL
# trace ring buffer) that dumps on timeout.
export TORCH_NCCL_ASYNC_ERROR_HANDLING=1
export TORCH_NCCL_BLOCKING_WAIT=0
export TORCH_NCCL_DUMP_ON_TIMEOUT=1
export TORCH_NCCL_TRACE_BUFFER_SIZE=20000

# Watchdog timeout — short enough to catch a hang quickly, long enough
# that a legitimate slow step does not trigger it. Default 10 minutes;
# scale per workload.
export TORCH_NCCL_HEARTBEAT_TIMEOUT_SEC=600

# Pin the fabric env so a per-run drift does not change behaviour.
export NCCL_IB_HCA=mlx5_0,mlx5_1,mlx5_2,mlx5_3,mlx5_4,mlx5_5,mlx5_6,mlx5_7
export NCCL_SOCKET_IFNAME=ib0
```

The flight recorder and `TORCH_NCCL_DUMP_ON_TIMEOUT` are the single
most useful lever on PyTorch ≥ 2.1: on a watchdog timeout each rank
dumps the last N collective operations, so you can see which rank was
missing from the collective that stalled.

#### 2.1.2 Sidecar collection

On each node, run a sidecar process (a systemd unit or a container
started by the scheduler prolog) that samples the state every 30 s:

```bash
#!/usr/bin/env bash
# nccl-sidecar.sh: periodic state capture for every training job.
# Started by the scheduler prolog; killed by the epilog.
set -euo pipefail
JOB="${SLURM_JOB_ID:-local}"
OUT="/var/log/nccl-sidecar/${JOB}/$(hostname -s)"
mkdir -p "${OUT}"
while sleep 30; do
    ts=$(date -u +%Y%m%dT%H%M%SZ)
    nvidia-smi --query-gpu=index,utilization.gpu,memory.used,ecc.errors.corrected.aggregate.total,ecc.errors.uncorrected.aggregate.total \
               --format=csv,noheader > "${OUT}/gpu-${ts}.csv"
    ibstat                               > "${OUT}/ibstat-${ts}.txt"
    perfquery -x 1 1                     > "${OUT}/perfquery-${ts}.txt" 2>&1 || true
    ss -tnp                              > "${OUT}/ss-${ts}.txt" 2>&1 || true
done
```

Add a hook that, on watchdog timeout, dumps every rank's stack:

```bash
# on_timeout.sh — invoked by the training launcher when the watchdog
# fires. Captures Python + CUDA state before the job is torn down.
for pid in $(pgrep -u "${USER}" -f "torch.distributed.run"); do
    py-spy dump --pid "${pid}" > "${OUT}/pyspy-${pid}.txt" 2>&1 || true
done
nvidia-smi -q -x > "${OUT}/nvidia-smi.xml"
dmesg -T | tail -n 1000 > "${OUT}/dmesg.txt"
```

The sidecar has no business running training-side logic; its only job
is to leave enough breadcrumbs that the *next* hang does not need to
reproduce in order to be understood.

#### 2.1.3 Deterministic re-run

Once the harness has captured a hang:

- Freeze the full environment (`env | sort > env.txt`), image digest,
  NCCL version (`python -c "import torch; print(torch.cuda.nccl.version())"`),
  and driver version.
- Re-run on the same node set with the same seed. NCCL's own
  behaviour depends on the detected topology, which can change if a
  node is replaced; pin the node set for the next 24 h of reruns.
- Keep *every* harness artefact across reruns, not just the one that
  hung. Comparing a hung-run flight recorder to a healthy-run flight
  recorder is the fastest way to localise the missing rank.

### 2.2 Triage path from the captured state

Walk the mod-105/exercise-03 fault tree against the harness output:

| Captured evidence | Branch of the tree |
|---|---|
| NCCL log stops after `Bootstrap : Using …` on one rank | A — bootstrap / OOB |
| All ranks initialised, hang before first collective | B — graph / transport setup |
| First collective started, flight recorder shows some ranks completed step N, others still on N | C — RDMA / fabric fault (or D) |
| Flight recorder shows *one* rank behind by one step | D — framework divergence |
| Only hangs at tensor size X | E — algorithm / OOM boundary |

The drill adds one extra step: *before* walking the tree, run through
the sidecar output for the same window as the hang. Specifically:

- Any `perfquery` snapshot that shows a non-zero
  `LinkErrorRecoveryCounter`, `PortRcvErrors`, or `SymbolErrorCounter`
  delta against the previous sample → branch C, and the suspect HCA is
  named.
- Any `dmesg` XID line within the hang window → branch E (hardware
  side) regardless of what the NCCL log says.
- `py-spy` outputs where one rank's main thread is in
  `dataloader.__next__` while the others are inside
  `ProcessGroupNCCL::broadcast` → branch D, with the framework-side
  rank named.

Branch-to-owner routing:

- A, B, (part of) E → fabric engineer.
- C → fabric engineer, likely with vendor RMA.
- D → ML framework / model owner; return the ticket.
- NCCL internal assertion / argcheck warning → NCCL/PyTorch upstream;
  file an issue with the flight-recorder dump.

### 2.3 Building the minimal reproducer

Once the harness localises the hang to a branch, build the smallest
NCCL-only reproducer that still exhibits it. Doing this is not
optional — a 20-minute hang in a two-hour training run is not something
anyone upstream will reproduce without a minimal case.

Template:

```python
# repro.py
import os, sys, time, torch, torch.distributed as dist
dist.init_process_group(backend="nccl")
rank = dist.get_rank(); world = dist.get_world_size()
dev = torch.device(f"cuda:{rank % torch.cuda.device_count()}")
torch.cuda.set_device(dev)

# Reproduce the exact sequence the harness showed hung. Keep tensors
# small (1 MiB) unless the hang only occurs at a specific size.
x = torch.zeros(1 << 20, dtype=torch.float32, device=dev)

for i in range(10_000):
    # The exact collective that stalled, from the flight recorder.
    dist.all_reduce(x)
    if rank == 0 and i % 100 == 0:
        print(f"step {i}", flush=True)
```

Make one of three cuts, matched to the hang branch:

- **Branch B/C**: the collective + env are enough; no model needed.
  Expect the reproducer to hang inside an hour on the same node set.
- **Branch D**: add the branching behaviour explicitly. If the hang is
  because one rank skipped a collective, express that in the
  reproducer:
  ```python
  if rank == 0 and i == 1234:
      continue  # deliberately skip; reproduces the real bug.
  ```
- **Branch E**: sweep tensor size inside the loop, emitting the
  current size before each `all_reduce`. The hang will pin to a
  specific size with a short run.

Once the reproducer hangs, re-run it under the harness. If the
reproducer reproduces the full-system hang and the sidecar logs match,
the ticket can move upstream.

### 2.4 Owner handoff

Each triage ends with a written handoff. Template:

```
Hang ID: <SLURM_JOB_ID>-<timestamp>
Branch: <A/B/C/D/E> — <one-line why>

Signal:
  - <NCCL log line> OR <flight recorder excerpt>
  - <perfquery counter delta> (if branch C)
  - <py-spy excerpt> (if branch D)

Minimal reproducer: <path to repro.py and run.sh>
Reproduced: <yes / no / N attempts, M hangs>
Scope: <single node / single pair / single leaf / full pod>

Owner routing: <fabric / vendor / framework / NCCL>
Outstanding evidence to collect: <any missing piece before close>
```

A ticket without this handoff is an expensive guess; a ticket with it
has a single owner who can act.

## 3. Validation steps

- Simulate a hang on a lab cluster by firewalling one rank's OOB port
  with the harness running. Confirm:
  - The NCCL log shows the bootstrap stall.
  - `py-spy` dumps are produced for every rank.
  - The PyTorch flight recorder dumps.
  - The handoff template can be filled in without reproducing the hang
    a second time.
- Simulate branch D by adding a deliberate `if rank == 0: continue`
  skip around a collective. Confirm the flight recorder names the
  rank that failed to arrive and that the harness routes to the
  framework owner.
- Simulate branch C by shutting one HCA port (`ibportstate … down`)
  mid-run on a lab cluster. Confirm `perfquery` deltas identify the
  port and the handoff routes to the fabric engineer.
- Run the harness on a known-good job for a week. Confirm the baseline
  log volume is tolerable (NCCL INFO at init only; the sidecar's 30 s
  interval is the dominant steady-state cost).

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|---|---|---|
| Harness enables NCCL INFO + flight recorder + watchdog by default | 15% | `TORCH_NCCL_DUMP_ON_TIMEOUT=1` and friends set in the prolog, not ad hoc. |
| Sidecar captures per-node fabric + GPU counters on a timer | 10% | `perfquery`/`ibstat`/`nvidia-smi` at ≤ 60 s interval. |
| On-timeout hook captures per-rank Python stacks | 10% | `py-spy dump` for every PID before teardown. |
| Walks the mod-105/ex-03 fault tree deterministically from captured state | 15% | Per-branch routing rule exists. |
| Minimal reproducer template exists and matches each branch | 15% | A, B, C, D, E each have a cut recipe. |
| Owner handoff template lists signal, scope, owner, and open evidence | 10% | Template included; fields unambiguous. |
| Pinned environment + container digest + NCCL version captured per run | 10% | `env.txt` and version file in the artefact dir. |
| Runs the drill on a *simulated* hang, not only on the real incident | 10% | Validation steps rehearsed in a lab. |
| References official NCCL + PyTorch flight-recorder documentation | 5% | Links present. |

Pass bar: ≥ 70% total *and* the first three criteria all scored. Those
three are what turn a one-shot into a reproducible.

## 5. Common mistakes

- **Enabling NCCL debug only after a hang.** NCCL does not retroactively
  print its graph decisions. Debug must be on *before* the next
  reproduction, every time.
- **Running only `NCCL_DEBUG=INFO` without `NCCL_DEBUG_SUBSYS=NET,GRAPH`.**
  The default INFO subsystem omits the NET and GRAPH chatter that
  localises transport and topology issues.
- **Killing a hung job before `py-spy` runs.** Once the training
  process group exits, every rank's stack is gone. The on-timeout hook
  must run before SIGKILL.
- **Trusting the flight recorder on PyTorch < 2.1.** The buffer and
  dump-on-timeout features landed in 2.1. On older versions the hook
  silently does nothing; falling back to per-rank stacks is the
  required workaround.
- **Reproducing with a full training script.** A 2-hour reproduction
  loop with a 1-in-20 hang rate is 40 hours; the same hang in a
  minimal reproducer takes minutes. Always build the reproducer before
  escalating.
- **Blaming NCCL on branch-D hangs.** When the signal is "one rank
  never called the collective", the bug is in the framework / model
  code, not NCCL. Return the ticket with the `py-spy` dump attached.
- **Reseating cables on a hunch.** A reseat before the sidecar
  evidence is collected destroys the counter deltas that would have
  pointed at the fault.
- **Replacing a node without node-set pinning.** If the hang
  reproduces 1-in-20 and you swap a node, you have changed the
  topology and may lose the reproduction. Pin the node set across the
  first full triage cycle.

## 6. References

- NVIDIA NCCL User Guide — Troubleshooting (hang signatures, debug
  output, flight recorder context):
  <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/troubleshooting.html>
- NVIDIA NCCL User Guide — Environment Variables (`NCCL_DEBUG_*`,
  `NCCL_IB_*`, `NCCL_SOCKET_IFNAME`):
  <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html>
- PyTorch distributed — NCCL backend, watchdog, flight recorder, and
  `TORCH_NCCL_*` env vars:
  <https://docs.pytorch.org/docs/stable/distributed.html>
- PyTorch flight recorder blog / release notes (introduced in
  PyTorch 2.1):
  <https://pytorch.org/docs/stable/elastic/run.html>
- NVIDIA developer blog — "Debugging a Mixed Python and C Language
  Stack" (background for `py-spy` on GPU workloads):
  <https://developer.nvidia.com/blog/debugging-a-mixed-python-and-c-language-stack/>
- `py-spy` project (used for live Python stack sampling):
  <https://github.com/benfred/py-spy>
- NVIDIA / Mellanox OFED command reference (`perfquery`, `ibstat`,
  `ibv_devinfo`):
  <https://docs.nvidia.com/networking/display/mlnxofedv23010508/ofed+command+reference>
- InfiniBand Trade Association — port counter semantics (for branch-C
  triage):
  <https://www.infinibandta.org/ibta-specifications-download/>

<!-- Source-policy note: the module-level approved sources (OWASP ML
Top 10, MITRE ATLAS, NIST AI RMF) govern AI system risk and do not
cover collective-library debugging. NVIDIA (NCCL), PyTorch, and the
InfiniBand Trade Association are the authoritative sources for this
topic and are used throughout. -->
