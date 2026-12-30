# exercise-01 — Burn-In Protocol Authoring for a New Cluster · Reference Solution

## 1. Solution overview

A burn-in protocol is the written, time-boxed sequence of tests a new (or
re-cabled) AI cluster must pass before it is handed to users. "New" covers
both green-field builds and anything that materially changes the fabric or
the compute: a new leaf, a firmware bump, a cable swap on more than a few
ports, a node replacement from a different HGX SKU. Skipping burn-in and
handing a freshly-cabled pod directly to training almost always surfaces
the same classes of fault a week later, only this time inside a long-running
job with a six-digit-dollar restart cost.

This solution gives:

- A **phase layout** (DOA → soak → performance baseline → acceptance)
  justified against the failure modes each phase is designed to surface.
- A **worked protocol** for a representative 128-node H100 pod.
- An **artefact inventory** that tells the next engineer which files must
  exist at the end of burn-in.
- A **rubric** so reviewers can grade a learner's authored protocol
  consistently.

The protocol is deliberately *vendor-agnostic in structure*, with
concrete tool choices named for the common NVIDIA + Mellanox stack.

### Reference cluster used in the worked example

- 128 nodes, 8× H100 SXM per node, NVLink 4 + NVSwitch intra-node.
- 400 Gb NDR InfiniBand compute fabric, rail-optimised, 8 rails per node,
  2-tier fat-tree.
- 200 Gb Ethernet storage fabric, RoCEv2.
- Shared parallel file system with per-tenant isolation.
- One head / login node, two Slurm controllers, two UFM/subnet-manager
  nodes.

## 2. Implementation — authored protocol

### 2.1 Phase layout and intent

| Phase | Duration | Intent | Failure modes it surfaces |
|---|---|---|---|
| P0 Inventory & cabling audit | hours | The cluster *is* what the design doc says. | Mis-cabled rails, mis-labelled ports, missing MCA cards, wrong GPU SKUs. |
| P1 Dead-on-arrival (DOA) | hours | Every node powers up, boots, lights up every GPU, every NIC. | DIMM failures, missing HCAs, dead NVLinks, bad PCIe risers. |
| P2 Component soak | 24–72 h | Hardware that works under one-shot does not fail under heat. | Thermal throttling, infant-mortality GPUs, memory errors, PSU brown-outs, fan failures. |
| P3 Fabric soak | 24–48 h | Fabric links do not flap, counters stay clean under full load. | Marginal cables / transceivers, SM instability, PFC storms on RoCE, SHARP tree instability. |
| P4 Performance baseline | 8–24 h | The cluster hits the contracted perf numbers *before* real workloads touch it. | Rail-pinning misconfig, NCCL algorithm regressions, storage throughput shortfall. |
| P5 Acceptance gates | 8–24 h | A named workload (MLPerf / HPL / internal) passes end-to-end at expected scale. | Anything that only shows up under a real training step (topology-aware allocator interaction, checkpoint I/O cliffs). |
| P6 Sign-off | hours | Artefacts exist, counters are frozen, waivers logged. | Missing evidence; nobody knows the baseline to compare against later. |

Phases run in order; a phase may re-enter if its exit criteria fail. P0–P3
*must* pass before P4 — running performance tests on a flapping fabric
produces baseline numbers you cannot later trust.

### 2.2 P0 — Inventory and cabling audit

Exit criterion: the physical build matches the design.

Checks:

- Node inventory: expected count, correct GPU SKU per node
  (`nvidia-smi -q | grep 'Product Name'`), correct DIMM population
  (`dmidecode -t memory`), expected HCA model and firmware
  (`ibv_devinfo -v`, `mlxfwmanager --query`).
- Cable audit: every switch port is in the intended rail / tier
  (`ibnetdiscover` on IB, `lldptool -i … -t … -V chassisID` on Ethernet).
  Compare to the design bill-of-materials (BoM); produce a diff.
- Serial-number manifest captured and committed alongside the design doc.

Artefacts: `p0/inventory.csv`, `p0/cabling_diff.txt`.

### 2.3 P1 — DOA

Exit criterion: every component the design promises is reachable and
responding.

Scripts (run against every node):

```bash
# GPU DOA
nvidia-smi -q -x  > p1/${NODE}.gpu-xml
nvidia-smi nvlink -s > p1/${NODE}.nvlink
nvidia-smi topo -m   > p1/${NODE}.topo

# NIC / IB DOA
ibstat               > p1/${NODE}.ibstat
ibv_devinfo -v       > p1/${NODE}.ibv
rdma link show       > p1/${NODE}.rdma

# Node health
dmesg -T             > p1/${NODE}.dmesg
lscpu                > p1/${NODE}.lscpu
free -h              > p1/${NODE}.mem
```

Fail criteria that stop the phase:

- Any GPU count less than the SKU spec (missing GPUs under NVLink
  degradation → check `nvidia-smi nvlink -s` for `inactive` lanes).
- Any NIC absent or at reduced width/speed (expected PCIe Gen5 x16, actual
  Gen4 x8 implies a reseat).
- Any node whose `dmesg` shows `Xid`, `machine check`, `PCIe AER`, or
  `thermal throttling` during boot.

### 2.4 P2 — Component soak

Exit criterion: no hardware fault signature appears while every component
is under sustained load for a defined window.

Workloads:

- **GPU**: `dcgmi diag -r 4` (aka long diagnostic) on every node in
  parallel; log `--jsonPath` output. Follow with a 4–8 h
  `nvidia-smi stress` or a custom GEMM soak that keeps every SM busy.
- **CPU + memory**: `stress-ng --cpu 0 --vm 0 --vm-bytes 80% --timeout 4h`
  on every node, concurrent with GPU load so power draw is realistic.
- **Node-local storage**: `fio --name=nvme-soak --ioengine=libaio
  --direct=1 --rw=randrw --bs=128k --numjobs=16 --iodepth=32 --size=50%
  --time_based --runtime=4h` against each local NVMe.

Signals to watch (export to Prometheus / log file every 10 s):

- Per-GPU temperature, power, SM clock, memory-bus ECC counters
  (`nvidia-smi -q -d ECC,TEMPERATURE,POWER,CLOCK`).
- BMC inlet/outlet temp per node.
- Per-GPU throttle reasons (`nvidia-smi --query-gpu=clocks_throttle_reasons.active --format=csv`).
- Host-memory ECC (`edac-util -r`), PCIe AER counters (`dmesg`).

Fail criteria:

- Any `Xid` other than those explicitly waived in the vendor's known-good
  list.
- Any `HW Slowdown` / `Thermal Slowdown` throttle reason that is not
  explained by inlet temperature exceeding the spec.
- Rising-with-time ECC (uncorrected) on any component; single-bit events
  within vendor spec are logged but do not fail the phase.

### 2.5 P3 — Fabric soak

Exit criterion: the fabric moves traffic continuously at design
bandwidth, counters stay flat, no link flaps.

Workloads:

- **Point-to-point**: an `ib_write_bw` / `ib_read_bw` mesh across every
  node pair in a leaf and a sample across leaves — covered in detail in
  exercise-02.
- **Collective**: `nccl-tests all_reduce_perf -b 1G -e 4G -f 2` on the
  full node count, iterating for the whole soak window.
- **Topology-aware stress**: deliberately push a run that forces the
  worst-case placement (spanning the spines) so the uplinks see
  sustained bandwidth.

Counters, sampled every 30 s, diff per window:

- IB: `perfquery -x` for every HCA port, every switch port. Watch
  `SymbolErrorCounter`, `LinkErrorRecoveryCounter`, `LinkDowned`,
  `PortRcvErrors`, `PortXmitDiscards`, `PortRcvRemotePhysicalErrors`.
- RoCE: switch-side CRC, per-priority PFC Rx/Tx counters, ECN marked
  packet counters, buffer discards. On the host NIC: ethtool `-S`
  counters.
- Subnet manager: `ibdiagnet` runs at start, middle, and end of P3; diff
  the reports, any new error is a fail.

Fail criteria:

- Any `LinkDowned` increment on a production port during the soak.
- Rising `SymbolErrorCounter` or `PortRcvErrors` on the same port across
  consecutive windows (one-off errors are logged; a trend is a fail).
- Switch log containing PFC pause-storm, buffer overflow, or BGP flap
  entries.

### 2.6 P4 — Performance baseline

Exit criterion: measured numbers meet the contracted spec within a stated
tolerance.

Covered in detail in exercise-02 (`perftest` + `nccl-tests`) and
exercise-03 (MLPerf / HPL). The burn-in protocol references those exercises
rather than duplicating them.

What the protocol *must* capture here:

- A frozen, committed baseline per collective per message size (the JSON
  sweep from the mod-105/exercise-06 tooling).
- An HPL run at full scale with the Rmax/Rpeak ratio captured.
- An MLPerf Training run (if contracted) or an internal end-to-end
  workload that spans ≥ 30 minutes of real training.

### 2.7 P5 — Acceptance gates

Exit criterion: the named acceptance workload completes at contracted
scale within the contracted wall-clock.

This is the step where the operations team, the ML team, and (if
present) the vendor acceptance witness co-sign that the pod is fit for
service. The exact workload is contract-dependent; typical choices are
MLPerf Training / Inference reference workloads, HPL, and an internal
representative training step.

### 2.8 P6 — Sign-off and artefact inventory

Every burn-in ends with a committed directory of evidence. The protocol
*mandates* which files must exist; a pass without them is not a pass.

```
/burn-in/<cluster>/<yyyy-mm-dd>/
├── design/
│   ├── BoM.csv
│   ├── topology.pdf
│   └── fabric-plan.md
├── p0/
│   ├── inventory.csv
│   └── cabling_diff.txt
├── p1/
│   └── <node>.{gpu-xml,ibstat,ibv,rdma,dmesg,...}   # per node
├── p2/
│   ├── dcgmi/<node>.json
│   ├── stress-ng/<node>.log
│   └── fio/<node>.json
├── p3/
│   ├── perftest/<pair>.json
│   ├── nccl-tests/<run>.json
│   ├── perfquery/<window>.csv
│   └── ibdiagnet/{start,mid,end}.out
├── p4/
│   ├── baseline/<op>.json             # the committed baseline
│   ├── hpl/HPL.out
│   └── mlperf/results.json            # if contracted
├── p5/
│   └── acceptance/<workload>.log
├── waivers/
│   └── <id>.md                        # one file per known-defect waiver
└── SIGN-OFF.md                        # names, dates, decision, residuals
```

`SIGN-OFF.md` is signed by the fabric engineer, the operations lead,
and (if a vendor acceptance is contracted) the vendor engineer. It lists:

- Decision: pass / pass-with-waivers / fail.
- For each P0–P5 phase: result + pointer to artefacts.
- Residual waivers: node/port/component + known behaviour + ticket.
- Baseline references: which files are the authoritative perf baseline.

## 3. Validation steps

A learner-authored protocol is validated by walking it on paper against a
*salted* cluster where known defects have been injected. Suggested salting
set (one or two per review):

1. One node with a dead HCA port.
2. One node with a thermal-throttling GPU (`nvidia-smi` dies after 10 min
   at full load).
3. One optical cable with elevated BER (incrementing
   `SymbolErrorCounter` under load, no `LinkDowned`).
4. One leaf-switch firmware older than the acceptance spec.
5. One node with an older GPU driver.

A protocol passes validation if, when walked, each salted defect is caught
in the phase named in §2.1 for that failure class:

- (1) caught in P1 (ibstat/rdma link).
- (2) caught in P2 (dcgmi diag + throttle counter).
- (3) caught in P3 (perfquery counter trend during soak).
- (4) caught in P0 (inventory check against spec).
- (5) caught in P0 (same).

A protocol that only catches (1)–(5) in P5 (the named workload) is a
protocol that *works*, but it is not a burn-in — it is the user doing
QA for you.

## 4. Rubric / review checklist

| #  | Criterion                                                                                       | Weight |
| -- | ---------------------------------------------------------------------------------------------- | ------ |
| R1 | All six phases (P0–P6) present with explicit intent and exit criteria.                         | 15%    |
| R2 | Each phase names the specific tool / command that produces evidence.                           | 15%    |
| R3 | Fail criteria are measurable (counter name, threshold, duration), not "if it looks wrong".     | 15%    |
| R4 | P4 references a committed baseline file, not a human recollection of numbers.                  | 10%    |
| R5 | Artefact inventory (the directory tree) is specified and matches phase outputs.                | 10%    |
| R6 | Sign-off section names at least two roles and lists residual waivers as individual tickets.    | 10%    |
| R7 | Waivers are time-boxed; the protocol forbids open-ended waivers.                                | 5%     |
| R8 | References official vendor documentation for every non-trivial tool invocation.                 | 10%    |
| R9 | Salted-defect walk-through (§3) catches at least 4 of 5 injected defects in their named phase. | 10%    |

Pass bar: ≥ 70% total *and* R1, R3, R5 all scored. The three required
criteria together guarantee a protocol that can be *executed*, not just
read.

## 5. Common mistakes

- **Collapsing P2 and P3 into a single soak.** Fabric faults under
  compute-only load look very different from fabric faults under
  all-reduce load; combining them hides which half is the problem.
- **Starting perf baselines before fabric soak is clean.** The resulting
  numbers are unreliable. Any drift later is unprovable because the
  baseline was taken on a flaky fabric.
- **Baselines by human recollection.** "We saw about 390 GB/s" is not a
  baseline; a committed JSON file at a named path is a baseline.
- **Open-ended waivers.** "Port xyz is marginal — ignore it" becomes an
  invisible ceiling six months later. A waiver has a ticket, an owner,
  and an expiry.
- **Single-threshold gates.** A counter hitting a value once is not a
  fail; a counter *trending* is. The protocol names the window, not just
  the number.
- **Skipping P0 because the cabling diagram is "obviously correct."** It
  isn't. Field build errors are the single most common failure class on
  new pods, and they are the cheapest to fix if caught before P1.
- **Running MLPerf as the first workload.** MLPerf is useful as an
  acceptance witness. It is a terrible debugger: most failures manifest as
  "job crashed after 20 minutes" with no useful fabric signal. Work up
  through P2/P3/P4 first.
- **Not freezing firmware before P3.** If driver / HCA / switch firmware
  moves during burn-in, the baseline captured in P4 does not describe the
  cluster the users receive.
- **Treating SHARP enablement as decorative.** On an IB fabric contracted
  for SHARP acceleration, P3 must exercise SHARP trees under load. A
  broken tree manifests only at collective scale and only once SHARP is
  configured.

## 6. References

- NVIDIA DCGM User Guide — diagnostic levels and interpretation:
  <https://docs.nvidia.com/datacenter/dcgm/latest/user-guide/dcgm-diagnostics.html>
- NVIDIA `nvidia-smi` manual — query flags used in P1/P2:
  <https://docs.nvidia.com/deploy/nvidia-smi/index.html>
- NVIDIA NCCL User Guide — Testing and troubleshooting:
  <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/troubleshooting.html>
- NVIDIA `nccl-tests` repository (performance test methodology):
  <https://github.com/NVIDIA/nccl-tests>
- OFED / `perftest` — `ib_write_bw`, `ib_read_bw`, `ib_send_bw` methodology:
  <https://github.com/linux-rdma/perftest>
- NVIDIA UFM / `ibdiagnet` / `perfquery` command reference:
  <https://docs.nvidia.com/networking/display/mlnxofedv23010508/ofed+command+reference>
- InfiniBand Trade Association — port counter semantics (for fail
  thresholds in §2.5):
  <https://www.infinibandta.org/ibta-specifications-download/>
- MLCommons — MLPerf Training rules (for P5 acceptance scope):
  <https://mlcommons.org/benchmarks/training/>
- Netlib — HPL benchmark and tuning:
  <https://netlib.org/benchmark/hpl/>
- `fio` documentation (used in P2 node-local storage soak):
  <https://fio.readthedocs.io/>
- `stress-ng` reference (used in P2 CPU/memory soak):
  <http://web.archive.org/web/20260606032711/http://web.archive.org/web/20260606032711/https://wiki.ubuntu.com/Kernel/Reference/stress-ng>

<!-- Source-policy note: the module-level approved sources (OWASP ML Top
10, MITRE ATLAS, NIST AI RMF) govern AI system risk and do not cover
hardware burn-in or qualification tooling. Official NVIDIA, MLCommons,
OFED, and InfiniBand Trade Association documentation is the
authoritative source for this topic and is used throughout. -->
