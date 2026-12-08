# exercise-03 — NCCL Hang End-to-End Diagnosis Drill · Reference Solution

## 1. Solution overview

"My NCCL job is hung" is the single most common collective-comms ticket. The
right response is a **scripted, repeatable diagnosis path**, not inspiration.
This solution gives:

- A fault tree that walks from *symptom* (hang/stall) to *root cause* class
  (bootstrap, topology, transport, hardware, framework misuse).
- The exact tools and env vars to collect evidence at each branch.
- A worked example that resolves a representative hang using that path.

The diagnosis path is intended to be executable by an on-call engineer at 3am
who did not write the training script.

## 2. Implementation

### 2.1 Fault tree

```
NCCL job stalls / times out
│
├─ A. Nothing ever logged beyond ranks initializing
│    → Bootstrap problem (OOB TCP)
│      - Check NCCL_SOCKET_IFNAME correct on every host
│      - Check that all nodes resolve each other (DNS + firewall on OOB port)
│      - Check cluster scheduler's IP export matches the IP NCCL is binding
│      - Look for "NCCL INFO Bootstrap : Using <iface>:<ip>" on every rank
│
├─ B. "NCCL INFO" shows all ranks but hangs before first collective completes
│    → Graph / transport setup problem
│      - NCCL_DEBUG=INFO, NCCL_DEBUG_SUBSYS=INIT,GRAPH,NET
│      - Look for "NET/IB : Using interface(s) …" and QP creation lines on every rank
│      - Compare the ring/tree each rank built; asymmetry = misdetected topology
│      - Check NCCL_IB_HCA pins the same HCA list on every host
│      - Check that IB SM is actually up and all ports are LinkUp/Active (ibstat)
│
├─ C. First collective starts, stalls mid-way, eventually hits watchdog
│    → RDMA / fabric fault
│      - PyTorch: look for "Watchdog caught collective operation timeout"
│      - Dump stuck rank's Python stack (py-spy dump --pid) + GPU state (nvidia-smi, cuda-gdb bt)
│      - RDMA counters: perfquery / rdma stats show link
│      - Check per-NIC PortRcvErrors, LinkDowned, SymbolErrorCounter
│      - RoCE: check PFC pause storms and ECN marking rates on ToR
│      - If one rank's NIC shows errors, isolate the node and retest without it
│
├─ D. Only some ranks are in the collective (count < world size)
│    → Framework-level divergence, not a NCCL bug per se
│      - Dataloader stuck on a slow worker
│      - A branch that calls a collective only on some ranks (common bug)
│      - Reproducibility test: force-abort one rank and inspect the others'
│        PyTorch watchdog timeout list — ranks it still waits for are the
"ones that never arrived"
│
└─ E. Only happens at a specific tensor size / step N
     → Memory pressure, CUDA OOM on one rank, or algorithm-boundary bug
       - Check dmesg for XIDs, oom-killer, CUDA assertions
       - Check NCCL version pinning; some sizes change algo and expose bugs
       - Try NCCL_ALGO=Ring to force a stable algorithm and retest
```

### 2.2 Standing collection recipe (always do these first)

Set on every rank for the next run:

```
NCCL_DEBUG=INFO
NCCL_DEBUG_SUBSYS=INIT,COLL,P2P,SHM,NET,GRAPH,TUNING
NCCL_ASYNC_ERROR_HANDLING=1          # PyTorch-level, surfaces NCCL errors
TORCH_NCCL_BLOCKING_WAIT=1           # or TORCH_NCCL_ASYNC_ERROR_HANDLING=1
TORCH_NCCL_DUMP_ON_TIMEOUT=1         # PyTorch >= 2.1 dumps NCCL flight record
TORCH_NCCL_TRACE_BUFFER_SIZE=20000
```

Collect per hang:

- `nvidia-smi` on every node (GPU utilisation, memory, XIDs in dmesg).
- `nvidia-smi nvlink -s` and `nvidia-smi topo -m` from one node per type.
- `ibstat`, `ibv_devinfo -v`, `rdma link show` from every node.
- `perfquery -x` or equivalent counter snapshot per IB/RoCE port.
- `dmesg -T | tail -n 500` per node.
- Per-rank Python stack: `py-spy dump --pid <pid>` for one rank per node.
- PyTorch flight-recorder dump (if enabled).

### 2.3 Worked example — stall after init

**Symptom:** 64-node × 8 H100 PyTorch job prints `NCCL INFO ... comm 0x… nranks
512` on every rank, then hangs for 10 minutes until the PyTorch watchdog fires.

**Walk the tree:** we are past A (bootstrap); the hang begins before the first
all-reduce completes — branch B/C boundary.

**Collect:**

- `NCCL INFO` across ranks shows all 512 ranks initialised.
- `NCCL_DEBUG_SUBSYS=NET` shows one node logs
  `NET/IB : Connection timeout to peer rank 184 on mlx5_3`.
- `ibstat` on the offending node shows `mlx5_3` `State: Active`, `Phys state:
  LinkUp`.
- `perfquery -x mlx5_3 1` shows `SymbolErrorCounter` incrementing.
- Rail map: rank 184 lives on the same rail (mlx5_3) and cross-checks with the
  switch-side counter. Switch port log shows CRC errors and intermittent
  LinkDowned events on the uplink.

**Root cause:** flapping uplink on the ToR attached to rank 184's rail
switch — not a NCCL bug, not a software config issue. The RDMA path exists on
the EP but the fabric is dropping.

**Remediation:**

- Drain the suspect node and the ToR port.
- Replace cable / transceiver.
- Re-run with the node back in service; sweep `nccl-tests`
  `all_reduce_perf -b 1M -e 1G` to confirm no residual errors.
- File hardware RMA with the switch and node vendor; keep the counter
  snapshots as evidence.

### 2.4 When to stop and ask for help

- Multiple ranks show matching CRC/symbol errors on different NICs → likely a
  switch-side problem; escalate to the fabric team before further isolation.
- `NCCL_DEBUG=INFO` shows `misc/argcheck.cc` warnings or
  `invalid usage` from NCCL — this is almost always a *framework* bug
  (collective called with mismatched shapes/dtypes across ranks); return the
  ticket to the ML engineer with the per-rank op dump.
- Hang reproduces with `NCCL_DEBUG=INFO` and clean counters → open an issue
  with NCCL/PyTorch with the flight-recorder dump attached.

## 3. Validation steps

- Dry-run the fault tree on a known-good job: verify the "healthy" log pattern
  for stages A–C so you can tell what missing lines mean when they don't
  appear.
- Fault-injection drill (on a lab cluster, not production):
  - A. Firewall the OOB port on one node → confirm bootstrap hang signature.
  - B. `NCCL_IB_HCA=mlx5_0` on one host, `NCCL_IB_HCA=mlx5_1` on another →
    confirm the asymmetric-topology signature.
  - D. Guard one collective behind `if rank == 0:` → confirm the
    missing-rank watchdog signature.
- Tooling readiness: on every production node, confirm `py-spy`, `ibstat`,
  `rdma`, `perfquery`, `nvidia-smi` are installed and runnable by the oncall
  account without extra privileges.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|---|---|---|
| Fault tree covers bootstrap, graph, transport, framework, hardware | 20% | A–E branches named and ordered by probability. |
| Names the specific log lines to grep for | 15% | Reader can `grep` for them without reading NCCL source. |
| Collects evidence before changing config | 15% | "Collect, then change" discipline is explicit. |
| Uses PyTorch flight recorder / watchdog correctly | 10% | `TORCH_NCCL_*` env vars listed with versions caveat. |
| Includes a worked example end-to-end | 15% | Walks from symptom to RMA with artefacts. |
| Defines "escalate" clearly | 10% | Criteria for stopping and paging fabric/vendor. |
| References official NCCL + PyTorch docs | 15% | Links present. |

## 5. Common mistakes

- Jumping to `NCCL_IB_DISABLE=1` as a first step — it hides the fault by
  forcing TCP.
- Running with `NCCL_DEBUG=INFO` *after* the hang is already in progress;
  NCCL does not retroactively print graph decisions. Enable debug before the
  next reproduction.
- Trusting `ibstat` alone; a link can be "Active" while drops are occurring.
  Always pair with counter deltas from `perfquery -x` taken before and after.
- Blaming NCCL for mismatched-shape collectives. These are framework bugs.
- Replacing hardware based on a single counter non-zero reading; always
  compare counter *deltas* over the suspect window.
- Not capturing per-rank Python stacks before killing the job — the only
  cheap evidence that a particular rank never entered the collective comes
  from the stack.

## 6. References

- NVIDIA NCCL User Guide — Troubleshooting (hangs, timeouts, debug):
  https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/troubleshooting.html
- NVIDIA NCCL User Guide — Environment Variables (debug subsys, IB timeout):
  https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html
- PyTorch distributed — NCCL backend, watchdog, flight recorder,
  `TORCH_NCCL_*` env vars:
  https://docs.pytorch.org/docs/stable/distributed.html
  https://docs.pytorch.org/docs/stable/elastic/run.html
- NVIDIA developer blog — "Debugging a Mixed Python and C Language Stack"
  (py-spy context for GPU workloads):
  https://developer.nvidia.com/blog/debugging-a-mixed-python-and-c-language-stack/
- NVIDIA networking diagnostics reference (`ibstat`, `ibv_devinfo`,
  `perfquery`):
  https://docs.nvidia.com/networking/display/mlnxofedv23010508/ofed+command+reference
- InfiniBand Trade Association — Volume 1 (port/counter semantics; for
  counter interpretation):
  https://www.infinibandta.org/ibta-specifications-download/
