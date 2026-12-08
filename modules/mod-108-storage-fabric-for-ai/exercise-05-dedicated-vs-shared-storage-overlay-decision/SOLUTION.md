# exercise-05: Dedicated vs. Shared Storage-Overlay Decision — Solution

## 1. Solution overview

The decision is whether the storage traffic for an AI cluster should
ride the *same* physical fabric as the collective traffic (a "shared
overlay": partitioned by QoS, by SL/VL on InfiniBand, or by PFC
priority / Traffic Class on RoCEv2) or whether storage should live on
its own switches and cables (a "dedicated storage fabric").

This is a design exercise, not an implementation one. The worked
answer is a decision framework + two reference scenarios, each with
the chosen path and the trade-offs explicitly named. The rubric grades
whether the learner's own cluster uses the framework defensibly, not
whether they picked the same answer the worked example did.

## 2. Implementation

### 2.1 The decision framework

Five axes to score:

**A. Bandwidth contention risk.** How large is storage BW relative to
collective BW on the same links during the *worst* overlap
(checkpoint-write concurrent with AllReduce tails, or dataloader
re-shuffle during an epoch boundary)?

- Green (< 5 % of collective BW on the same link) → shared is fine with
  basic QoS.
- Yellow (5–20 %) → shared only with strict QoS isolation and
  storage-ingress multi-pathing.
- Red (> 20 %) → dedicated.

**B. Tail-latency sensitivity of the collectives.** If NCCL AllReduce
step-time jitter is already a measurable fraction of the global step,
even a small storage incast can regress it. Jobs with large models and
short steps (large AllReduce bytes, 100–500 ms step time) are more
sensitive than jobs with long compute between collectives.

**C. Fault domain.** A dedicated storage fabric means storage outages
don't share a blast radius with compute-fabric outages (and vice
versa). This is positive for availability but negative for operational
cost (two fabrics to run).

**D. Cable, power, rack density.** A dedicated storage fabric roughly
doubles the top-of-rack cable count at each storage client and adds a
second set of spine switches. For dense AI racks already at the power
budget, this can be a hard no.

**E. Scale and growth path.** Below ~1024 GPUs with a mid-sized
parallel FS, a shared overlay usually suffices. Above ~4096 GPUs the
storage ingress starts to dominate and a dedicated fabric (or at
minimum a dedicated storage rail) is the common pattern.

<!-- Note: these scale thresholds are practitioner rules of thumb.
The decision in a given cluster must be re-derived from the bandwidth
budget of exercise-04, not applied as a universal law. -->

### 2.2 Decision tree

```
    (compute A) checkpoint BW > 20% of collective BW on worst link?
    ├── yes → DEDICATED
    └── no  → (B) is step-time tail already tight?
             ├── yes → DEDICATED  (unless QoS can prove isolation)
             └── no  → (C/D) does ops want a single fabric to run?
                      ├── yes and (E) scale ≤ 4k GPUs → SHARED w/ QoS
                      └── else                        → DEDICATED
```

The decision tree is intentionally conservative on the dedicated side.
AI training jobs are long and expensive; a shared overlay that saves
capex but regresses step time by 2 % costs more than the fabric.

### 2.3 Reference scenario 1: shared overlay (small / mid cluster)

Cluster: 256 GPUs, 32 nodes, dual NDR IB (400 Gb/s per port).
Parallel FS: 4-node Lustre with 2× NDR per OSS.
Workload: 70 B parameter pretraining, 60 s checkpoint stall budget.

Applying §2.1:

- A — Checkpoint BW ~16 Gb/s per node = 4 % of a 400 Gb/s port.
  Green.
- B — Step time ~10 s, collective tail has headroom. Not sensitive.
- C — Ops team runs one fabric today, wants to keep it that way.
- D — Rack-level cabling already at budget.
- E — 256 GPUs, well under 4 k.

Decision: **shared** overlay. Mandatory controls:

- Dedicated SL/VL on IB (e.g., SL 1) for LNet storage traffic; SHARP
  tree and NCCL continue on SL 0.
- OpenSM config partitions storage SL with its own VL mapping and MTU
  budget; UFM dashboards monitor PortXmitWait per SL.
- OSS nodes attach to both leaves per compute rack (dual-rail) so
  storage incast is split.
- Observability: `mountstats` + Lustre `lctl get_param` counters on
  clients; UFM telemetry on the fabric; nccl-tests regression gate in
  CI runs with and without parallel IOR load.

### 2.4 Reference scenario 2: dedicated storage fabric (large cluster)

Cluster: 4096 GPUs, 512 nodes, dual-port NDR + dual-port 200 GbE.
Parallel FS: 24-node WekaFS, RDMA over dedicated 200 GbE RoCE.
Workload: multi-model mix including vision-pretraining (dataset read
  is large, not negligible like the text-pretraining case) and one
  500 B model with short checkpoint cadence.

Applying §2.1:

- A — Vision-pretraining dataset read sustains ~30 Gb/s per node from
  a shared FS; at 512 nodes that is a wall. Red.
- B — 500 B model's step time tail is already monitored; adding
  storage flows to the same QoS lanes historically regressed it by
  measurable %.
- E — 4 k GPUs, at the threshold.

Decision: **dedicated** storage fabric. Rationale and controls:

- Compute fabric: NDR InfiniBand, SHARP-enabled, carries only NCCL
  and MPI.
- Storage fabric: 200 GbE RoCEv2 with PFC on a single priority,
  DCQCN tuned to the WekaFS write profile.
- Clients (compute nodes) run both the IB HCA and the RoCE NIC; the
  IB HCA is pinned to NCCL, the RoCE NIC is pinned to WekaFS.
  Verified with `netdev` bindings per workload.
- Blast radius: a RoCE storm cannot PFC-pause the IB subnet; an IB
  subnet-manager event cannot stall storage I/O.
- Cost: 2× cabling in the storage rack, 1× extra switch tier. Signed
  off against the alternative of step-time regression.

### 2.5 Hybrid patterns worth naming

- **Dedicated storage rail on a shared switch tier.** One of the two
  HCA rails per node is reserved for storage; both rails feed the
  same leaves. Cheaper than a full second fabric, but storage and
  compute still contend at the leaf buffer.
- **Dedicated storage fabric only for the parallel FS, shared for
  object store / home.** Enterprise S3 and home-dir NFS are low-BW
  and ride the compute fabric; only the hot training FS gets its own
  wires.
- **In-fabric replication peer for checkpoints.** Checkpoints write
  to peer-node host RAM (Gemini-style) first, then drain to storage
  asynchronously. Converts storage-fabric BW into *collective-fabric*
  BW during the drain. Decide which fabric is the easier bottleneck
  to live with.

### 2.6 What the writeup must contain

The fabric-engineer deliverable for this decision is a 1–2 page memo,
not a diagram alone. Required sections:

1. Cluster profile (GPUs, nodes, HCA/NIC count and speed, workload
   mix).
2. Budget pull-through from `exercise-04` — the BW numbers the storage
   path must carry at worst case.
3. Per-axis score (A–E) with evidence.
4. Decision: shared, dedicated, or hybrid, with the name of the
   hybrid pattern.
5. Mandatory controls for the chosen path: QoS mapping, isolation,
   observability counters, test cadence.
6. Review trigger: at what cluster size, workload change, or incident
   pattern the decision must be re-evaluated.

## 3. Validation steps

1. Learner produces a memo in the form of §2.6 for their own (real or
   assigned) cluster.
2. Each of the five axes is scored with at least one piece of evidence
   (a BW number, a historical step-time graph, a capex line-item).
3. Decision flows from the framework; a learner who picks "dedicated"
   must show that A or B is red; a learner who picks "shared" must
   show their QoS plan.
4. Mandatory controls are specific (named SL, named priority, named
   port) not generic ("we'll use QoS").
5. Review trigger is time-boxed or event-boxed (e.g., "revisit at
   2× GPU count or if NCCL step-time jitter p99 doubles").
6. The memo cites `exercise-04` numbers, not a vendor datasheet, for
   the BW inputs.

## 4. Rubric / review checklist

| # | Criterion | Weight |
| - | --- | --- |
| R1 | All five axes (A–E) explicitly scored with evidence. | 25% |
| R2 | Decision clearly identified (shared / dedicated / named hybrid) and matches the score. | 15% |
| R3 | For "shared" decisions, a concrete QoS isolation plan is attached (SL/VL on IB, PFC priority on RoCE). | 15% |
| R4 | For "dedicated" decisions, the fault-domain and cost case is made (not just "to be safe"). | 15% |
| R5 | Observability counters named (which counter on which component proves the chosen path is healthy). | 10% |
| R6 | Review trigger is specified (time-based or event-based). | 10% |
| R7 | Assumptions inherited from exercise-04 are explicit, not hand-waved. | 10% |

Pass bar: ≥ 70% total *and* R1, R3 (shared) or R4 (dedicated) scored.

## 5. Common mistakes

- Defaulting to "dedicated is safer" without any BW evidence; this
  wastes capex on small clusters and cable density on large ones.
- Defaulting to "shared with QoS" without specifying the QoS mapping;
  once the cluster is in production the SL/VL fight becomes
  politically expensive.
- Treating a single collective benchmark (`nccl-tests`) run without
  concurrent I/O as proof of safety. The relevant test is the
  *contending* case.
- Not naming a review trigger. A "shared" decision at 256 GPUs is
  often wrong at 2048 GPUs; without a trigger the cluster inherits a
  stale decision.
- Mapping checkpoint flows to the collective SL by accident, then
  discovering AllReduce regressions during the next checkpoint.
- Confusing "dedicated storage rail" (second HCA, shared leaves) with
  "dedicated storage fabric" (its own leaves and spine). They score
  differently on fault domain.
- Comparing vendor "wire rate" claims instead of the budgeted,
  measured BW from `exercise-04`.

## 6. References

- InfiniBand Trade Association, *IBTA Architecture Specification*,
  volume on SL/VL and Virtual Lane mapping (official IBTA link
  requires IBTA membership; the IEEE / OFED documentation mirrors
  the relevant mechanics):
  <https://www.infinibandta.org/ibta-specifications-download/>
- IEEE 802.1Qbb, *Priority-based Flow Control* (PFC):
  <https://standards.ieee.org/ieee/802.1Qbb/4425/>
- IEEE 802.1Qaz, *Enhanced Transmission Selection* (ETS) for
  priority-group bandwidth allocation:
  <https://standards.ieee.org/ieee/802.1Qaz/4426/>
- RFC 3168, *The Addition of Explicit Congestion Notification (ECN)
  to IP* (foundation for DCQCN):
  <https://www.rfc-editor.org/rfc/rfc3168>
- NVIDIA, *Spectrum-X Platform Design Guide* (RoCE / PFC / DCQCN for
  AI fabrics): <https://docs.nvidia.com/networking/>
- Lustre Operations Manual, "Advanced LNet Features and Tuning":
  <https://doc.lustre.org/lustre_manual.xhtml>
- Exercise-04 output of this module (the BW budget worksheet) is a
  required input to this decision.

<!-- Source-policy note: the role-level approved sources (OWASP ML Top
10, MITRE ATLAS, NIST AI RMF) are not authoritative for fabric
partitioning decisions. The IEEE / IBTA / IETF specifications and
vendor fabric design guides above are the correct references. -->
