# exercise-04: Spectrum-X Reference Build — Solution

## 1. Solution overview

This is a reference-architecture design exercise. The learner must
produce a buildable Spectrum-X RoCE fabric design for a stated cluster
size, including:

- The switch, NIC/DPU, and cable bill of materials.
- The physical topology (rails + leaf/spine) with over-subscription.
- The key Spectrum-X-specific features that must be enabled and why.
- The host-side RoCE config (from exercise-02) grounded to this build.
- A test plan that proves the Spectrum-X optimisations are actually
  on the wire.

NVIDIA Spectrum-X is a **platform**, not a single product. It is the
combination of:

1. **Spectrum switches** (Spectrum-3 / Spectrum-4 silicon; the 51.2 Tb/s
   Spectrum-4 family is the current generation for 400G/800G AI
   fabrics).
2. **BlueField-3 DPUs** (or ConnectX-7 / ConnectX-8 RNICs) on the host
   side, running NVIDIA's RoCE stack with Spectrum-X-aware congestion
   control.
3. **Spectrum-X software features**: adaptive routing, per-packet /
   per-flowlet spraying, closed-loop CC between the DPU and the
   switch, and the Spectrum-X telemetry plane.

The grader is checking whether the learner understands the *coupling*
between those three layers — Spectrum-X optimisations only land end
to end when all three are present.

## 2. Worked answer / Implementation (reference build for 1 024 GPUs)

### 2.1 Scope and assumptions

- **Compute**: 128 × DGX-class nodes, 8 GPUs per node, 1 024 GPUs
  total.
- **Per-GPU bandwidth target**: 400 Gb/s east-west (one rail per GPU
  at 400 GbE; 800 GbE if the GPU generation supports it).
- **Oversubscription**: 1:1 leaf-to-spine on the back-end training
  fabric (non-blocking).
- **Separate front-end**: management / storage / inference serving
  runs on a distinct Ethernet fabric and is **out of scope** for this
  exercise.
- **Workload**: large-model synchronous training (all-reduce
  collective dominant).

### 2.2 Topology

Pattern: **rail-optimised 2-tier Clos** per the Spectrum-X reference
design. Each GPU in a node is wired to the same *rail* leaf as the
same-indexed GPU in every other node, so a given all-reduce ring stays
on one rail across the fleet. Rail leaves are then interconnected via
a shared spine (or inter-rail spine) layer so that cross-rail traffic
has a path.

Sizing (for 1 024 GPUs, 400 GbE per GPU, 64-port 400 GbE leaves):

- **Rails**: 8 (one per GPU slot).
- **GPUs per rail**: 1 024 / 8 = 128.
- **Rail-leaf count per rail**: 128 / 32 = 4 leaves (32 server-facing
  ports used + 32 uplink ports on a 64-port 400 GbE switch).
- **Total rail-leaves**: 8 rails × 4 = 32.
- **Spine count**: must provide 32 × 32 = 1 024 uplink ports total;
  with 64-port 400 GbE spines, that is 16 spines. Each rail-leaf uses
  32 uplinks evenly distributed across the 16 spines (2 links per
  rail-leaf to each spine).

This yields 1:1 non-blocking on the back-end training fabric.

### 2.3 Bill of materials (indicative, not a quote)

| Item | Qty | Notes |
|---|---|---|
| NVIDIA Spectrum-4 64 × 400 GbE leaf switch (SN5600-class) | 32 | Rail leaves |
| NVIDIA Spectrum-4 64 × 400 GbE spine switch (same SKU) | 16 | Shared spine |
| NVIDIA BlueField-3 DPU, 2 × 400 GbE, back-end | 128 | 1 per node — serves all 8 GPUs (DPU-per-node vs. DPU-per-GPU vs. DPU-per-pair ratio varies by generation; confirm against the current Spectrum-X reference architecture before committing a BOM). |
| Multimode / active optical cables (400G-DR4 or 400G-SR8) | 1 024 server links + 1 024 fabric links | Mix per span length |
| Out-of-band management switch | 2 pair | Dedicated 1 GbE OOB |

(Spectrum-4 SKUs — SN5600 vs. SN5610 and port counts — should be
confirmed against the live NVIDIA documentation before this table is
quoted in a procurement context.)

### 2.4 Spectrum-X feature set to enable

The build is a "Spectrum-X deployment" only if the following are on:

1. **Adaptive routing (AR).** The switch picks the least-loaded of
   several equal-cost uplinks *per packet* (or per flowlet) rather
   than per flow, so a single large RoCE QP no longer pins to one
   path. Requires Spectrum silicon on both ends of the hop.
2. **Spectrum-X congestion control.** Closed-loop CC between the
   BlueField-3 DPU (or ConnectX RNIC) and the Spectrum switches — a
   richer signal than plain DCQCN, designed to react before PFC
   fires.
3. **DCQCN as fallback.** Keep RoCEv2 DCQCN parameters sensible so
   that if a non-Spectrum-X path is ever traversed (e.g. mixed-vendor
   lab), the fabric still behaves.
4. **PFC on the RoCE priority** with watchdog — the lossless backstop
   from exercise-02 is still required.
5. **ECMP hashing that includes UDP source port** — Spectrum-X AR
   layers on top of a sane ECMP baseline, not as a replacement.
6. **Spectrum-X telemetry**: What-Just-Happened (WJH) events on the
   switches, streamed into NetQ or a Prometheus pipeline.

### 2.5 Host side

Follows the exercise-02 reference: RoCEv2 (`cma_roce_mode = 2`),
PCP 3 / DSCP 26 for the RoCE priority, PFC on priority 3, ECN enabled,
BlueField-3 or ConnectX RNIC running the current NVIDIA firmware /
driver that advertises Spectrum-X-aware CC. GPUDirect-RDMA enabled on
all nodes.

### 2.6 Config outline (one Spectrum-4 leaf, Cumulus Linux)

```bash
# BGP underlay (Unnumbered)
nv set router bgp autonomous-system 65001
nv set router bgp router-id 10.0.1.1
nv set vrf default router bgp neighbor swp33-64 remote-as external
nv set vrf default router bgp address-family ipv4-unicast redistribute connected

# Lossless / RoCE priority (as in exercise-02)
nv set qos remark trust dscp
nv set qos remark dscp 26 traffic-class 3
nv set qos pfc profile roce priority 3 enable
nv set qos ecn profile roce priority 3 min-threshold 150000
nv set qos ecn profile roce priority 3 max-threshold 1500000
nv set qos ecn profile roce priority 3 probability 5
nv set qos pfc-watchdog profile roce priority 3 detect-time 200
nv set qos pfc-watchdog profile roce priority 3 restore-time 1100

# Spectrum-X specific: enable adaptive routing on uplinks
nv set interface swp33-64 router adaptive-routing enable on

# Apply
nv config apply
```

(The exact NVUE keyword for Spectrum-X adaptive routing has shifted
across Cumulus Linux releases; confirm against the current release
notes before copying this snippet into production.)

### 2.7 Day-2 operations

- **Telemetry**: WJH events, per-queue depth, PFC counters, CNP
  counters streamed to NetQ (or Prometheus via gNMI) with alerts on:
  sustained PFC TX on any port, queue-3 WRED hits above baseline, and
  BlueField-3 CC rate-reduction events.
- **Capacity headroom**: every rail must be able to lose two spines
  and still carry the workload; reserve ≥12.5 % path capacity.
- **Firmware discipline**: Spectrum-X behaviour depends on switch
  firmware, DPU firmware, and host driver being within the compatible
  matrix. Pin a tested combination and track it as a single release
  train.

## 3. Validation steps

1. **Underlay sanity.** Every leaf has BGP sessions up to every spine
   and the full `/32` loopback of every other leaf appears in the FIB.
2. **RoCE smoke test.** `ib_write_bw` between two GPUs on different
   racks within the same rail: within ~5 % of line rate.
3. **Cross-rail test.** `ib_write_bw` between two GPUs on different
   rails: within ~5 % of line rate; this is the hard test — any
   mis-hashing on the shared spine shows up here.
4. **Adaptive routing on wire.** Run NCCL `all_reduce_perf` across 64+
   GPUs; on an AR fabric a single collective ring should drive
   multiple uplinks on each leaf (visible in per-interface counters).
   If only one uplink lights up, AR is not actually on.
5. **CC on wire.** Create a 4:1 incast; confirm that WRED/ECN marks and
   DPU CC rate-reduction events appear *before* PFC TX counters move.
6. **PFC storm drill.** Hold a PFC asserter artificially on one port
   for ≥2× the watchdog detect-time; confirm the watchdog triggers
   and recovery completes within the restore time.
7. **End-to-end training benchmark.** Run a known collective-heavy
   training step (e.g. a distributed Megatron-LM step) and confirm the
   measured all-reduce bandwidth against the NVIDIA-published
   reference for the same cluster shape. (Specific numbers for a
   1 024-GPU all-reduce should be sourced from the current published
   Spectrum-X reference benchmark set; they shift with firmware and
   driver releases.)

## 4. Rubric / review checklist

- [ ] Topology is rail-optimised, not just a flat Clos.
- [ ] Non-blocking (1:1) is proven by port arithmetic, not asserted.
- [ ] BOM identifies Spectrum-4 (or current generation) and
      BlueField-3 (or current RNIC/DPU) consistently.
- [ ] The three layers (switch silicon + DPU + Spectrum-X software)
      are explicitly coupled — the reader understands you cannot get
      "Spectrum-X behaviour" from one layer alone.
- [ ] Adaptive routing and Spectrum-X CC are called out as the
      features that differentiate this from a plain RoCE fabric.
- [ ] Host-side RoCE config inherits the exercise-02 reference
      (DSCP 26, PFC on priority 3, ECN, watchdog).
- [ ] A validation plan exists and includes a *cross-rail* test —
      intra-rail tests are not sufficient.
- [ ] Any specific SKU, port count, or quoted benchmark is either
      sourced to current NVIDIA documentation or flagged as a
      research gap for a later confirmation pass.
- [ ] A capacity-headroom / resilience policy is stated (lose-two-
      spines rule or equivalent).
- [ ] Firmware/driver coherency is addressed as a day-2 risk.

## 5. Common mistakes

- Treating "Spectrum-X" as a single switch product and ignoring the
  DPU + software coupling.
- Specifying a flat Clos and calling it "rail-optimised" without the
  actual rail-to-rail wiring discipline.
- Over-subscribing the spine (e.g. 2:1) without justifying it from the
  collective pattern; synchronous training is extraordinarily
  sensitive to spine over-subscription.
- Omitting adaptive routing enablement in the config and expecting
  packet spraying to "just happen".
- Omitting the front-end fabric from the statement of scope, which
  invites unbounded storage/management traffic onto the RoCE fabric.
- Quoting precise throughput or latency numbers from marketing without
  a reference; grader will flag these.

## 6. References

- NVIDIA, *Spectrum-X Networking Platform*:
  https://www.nvidia.com/en-us/networking/spectrumx/
- NVIDIA, *Spectrum-X Reference Architecture / Design Guide* (current
  version in NVIDIA Networking docs):
  https://docs.nvidia.com/networking/
- NVIDIA Cumulus Linux, *Adaptive Routing / RoCE configuration* pages:
  https://docs.nvidia.com/networking-ethernet-software/cumulus-linux/
- NVIDIA BlueField-3 DPU product page and documentation:
  https://www.nvidia.com/en-us/networking/products/data-processing-unit/
- IBTA *InfiniBand Architecture Specification, Volume 1, Annex A17
  (RoCEv2)*: https://www.infinibandta.org/ibta-specification/
- NCCL documentation (collective communication testing):
  https://docs.nvidia.com/deeplearning/nccl/
