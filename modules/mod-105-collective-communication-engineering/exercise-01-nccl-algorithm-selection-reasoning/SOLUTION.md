# exercise-01 — NCCL Algorithm Selection Reasoning · Reference Solution

## 1. Solution overview

NCCL ships several algorithm families — **Ring**, **Tree**, **CollNet** (in-network
reduction via NVIDIA SHARP on InfiniBand), and **NVLS** (NVLink SHARP, intra-node
over NVSwitch) — and three wire protocols — **Simple**, **LL** (low-latency, 8-byte
elements), and **LL128** (low-latency, 128-byte flits, requires NVLink). The job
of the engineer is not to pick one algorithm globally but to understand the
**bandwidth–latency curve** each one draws and let NCCL's internal tuner pick,
only overriding (via `NCCL_ALGO` / `NCCL_PROTO`) when there is a measurable
reason.

This exercise walks a learner through that reasoning on three concrete shapes of
collective (small-message all-reduce, medium all-reduce, large all-reduce) and
three fabric shapes (single-node 8×H100 with NVLink/NVSwitch, multi-node
InfiniBand NDR with SHARP, multi-node RoCEv2 without SHARP).

## 2. Implementation

### 2.1 The mental model

For an all-reduce of message size `M` across `N` ranks:

| Algorithm | Latency term (α) | Bandwidth term (β) | When it wins |
|---|---|---|---|
| **Ring** | 2·(N−1)·α | 2·(N−1)/N · M·β | Large `M`; achieves near-peak bus bandwidth. Bandwidth-optimal for all-reduce. |
| **Tree (double binary)** | 2·log₂(N)·α | roughly 2·M·β | Small/medium `M` at large `N`; latency scales with log N instead of N. |
| **CollNet (SHARP)** | ~2·α (switch does the reduce) | Close to NIC line rate per port | Large `N`, all-reduce/all-gather/broadcast on an IB fabric whose switches expose SHARP aggregation trees. |
| **NVLS (NVLink SHARP)** | Lowest intra-node α | Near NVLink peak | Intra-node all-reduce on NVSwitch systems (DGX H100, HGX H100/H200, GB200). |

(α = per-hop latency; β = inverse bandwidth. The cost model is the standard
α-β model used in the NCCL design notes.)

Protocols:

- **Simple** — synchronizes with CUDA barriers; highest bandwidth at large M.
- **LL** — packs an 8-byte "flag + payload" element to skip the barrier; wins
  below a few tens of KB.
- **LL128** — uses 128-byte flits over NVLink; bandwidth close to Simple with
  latency close to LL. Not available without NVLink and sometimes gated by
  driver version.

### 2.2 Case A — Single DGX/HGX 8×H100 node, intra-node all-reduce

- Topology: 8 GPUs, NVSwitch, NVLink4 (900 GB/s aggregate per GPU).
- No NICs involved.
- Default choice NCCL will make: **NVLS** for medium/large messages, **LL128
  Ring** for smaller sizes on older platforms where NVLS is unavailable.
- Reasoning: With NVSwitch there is no bandwidth asymmetry between pairs, so
  the ring's "every link used" property is fully realised; NVLS exploits the
  in-switch reduction hardware when the platform exposes it.
- Operator override: leave NCCL alone. Setting `NCCL_ALGO=Tree` here hurts
  because the latency term is already tiny and the ring saturates NVLink.

### 2.3 Case B — 64 nodes × 8 H100, InfiniBand NDR fabric with SHARP enabled

- Topology: rail-optimized fat-tree, 8 NICs/node, SHARP aggregation trees
  configured on the switches, one GPU per NIC rail.
- Collective shapes:
  - **16 KiB all-reduce** (gradient tail / small tensor): **Tree + LL128**.
    α-dominated; tree halves the number of inter-node hops on the critical path
    vs. a 512-rank ring.
  - **16 MiB all-reduce** (bulk gradient): NCCL will typically pick
    **CollNet/SHARP + Simple** if the SHARP trees cover the job's ranks.
    Reduction happens inside the switch ASIC; each endpoint sees roughly one
    send and one receive of M bytes instead of the ring's 2·(N−1)/N·M.
  - **256 MiB all-reduce** (activation checkpoint transfer): **Ring + Simple**
    is competitive even where SHARP is present, because the ring saturates NIC
    bandwidth and SHARP can be capacity-limited by the number of aggregation
    nodes provisioned on the switch. Measure before overriding.

### 2.4 Case C — 64 nodes × 8 H100, 400G RoCEv2 fabric, no SHARP

- Topology: rail-optimized leaf-spine, lossless (PFC+ECN tuned), no in-network
  reduction.
- CollNet is **unavailable**; only Ring and Tree remain.
- Small/medium messages → **Tree + LL128** (if driver allows LL128 on NVLink
  intra-node segments) else **Tree + Simple**.
- Large messages → **Ring + Simple**.
- Operator action is usually about the *fabric*, not the algorithm:
  `NCCL_IB_HCA`, `NCCL_SOCKET_IFNAME`, PFC/ECN tuning. Forcing `NCCL_ALGO=Tree`
  for everything on this fabric penalises large all-reduces.

### 2.5 Decision procedure a learner should produce

1. **Characterise the job's message size histogram** (NCCL_DEBUG=INFO shows
   per-op sizes; framework profilers — Nsight Systems, torch.profiler — show
   the shapes).
2. **Characterise the fabric**: intra-node only? IB with SHARP? RoCE without
   SHARP? GPU:NIC ratio?
3. **Trust NCCL's tuner by default**. Run baseline `nccl-tests` sweep
   (`all_reduce_perf -b 8 -e 4G -f 2 -g <gpu/node>`).
4. **Only override when a sweep shows a dominated region**: e.g., Tree beats
   Ring at a size NCCL still selects Ring for. Document the override with the
   measurement that justifies it.
5. **Re-test on driver / NCCL / topology-file changes.** Tuner choices change
   between NCCL versions.

## 3. Validation steps

- Run `nccl-tests` `all_reduce_perf` with `NCCL_DEBUG=INFO` on the target
  fabric. Confirm per-size `Algo`/`Proto` lines appear and match expectations.
- For each of the three cases (A/B/C) above, produce a plot of bus-bandwidth
  vs. message size. Verify crossover points qualitatively match the α-β model.
- Sanity check: force `NCCL_ALGO=Ring,Tree,CollNet` one at a time
  (comma-separated acts as an allow-list) and confirm the tuner's default beats
  or ties each forced choice across the full sweep.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|---|---|---|
| Correctly names Ring, Tree, CollNet, NVLS and their regimes | 20% | All four, with α-β intuition. |
| Distinguishes algorithm from protocol (LL/LL128/Simple) | 15% | Explicit; does not conflate `NCCL_ALGO` and `NCCL_PROTO`. |
| Picks sensible defaults for intra-node, IB+SHARP, RoCE | 20% | Matches §2.2–2.4 or a documented equivalent. |
| Grounds overrides in measurement, not folklore | 20% | References nccl-tests sweep or a profiler trace. |
| Flags driver/NCCL version dependence | 10% | Mentions re-testing on upgrade. |
| Provides a repeatable decision procedure | 15% | Steps 1–5 (or equivalent) present. |

## 5. Common mistakes

- Treating `NCCL_ALGO=Tree` as "always better for low latency" and leaving it
  pinned for bulk gradient traffic.
- Forcing `NCCL_PROTO=LL` on multi-node runs without NVLink on the critical
  path — LL loses bandwidth and NCCL cannot use LL128 across NICs.
- Assuming CollNet/SHARP is on because switches support it. SHARP must be
  enabled (sharpd + aggregation manager) and the job must fall inside a
  provisioned aggregation tree; otherwise NCCL silently falls back.
- Forgetting that `NCCL_ALGO`/`NCCL_PROTO` are allow-lists; writing
  `NCCL_ALGO=Ring` disables Tree/CollNet entirely instead of nudging a
  preference.
- Comparing algorithms using wall-clock on one message size instead of a full
  sweep. The right picture is the whole bandwidth-vs-size curve.
- Pinning algorithms in a `Dockerfile` and never revisiting on NCCL upgrades.

## 6. References

- NVIDIA NCCL User Guide — Environment Variables (`NCCL_ALGO`, `NCCL_PROTO`,
  `NCCL_DEBUG`, `NCCL_DEBUG_SUBSYS`):
  https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html
- NVIDIA NCCL User Guide — Troubleshooting & Tuning:
  https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/troubleshooting.html
- NVIDIA NCCL API documentation (collectives and their semantics):
  https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/api/colls.html
- NVIDIA developer blog — "Massively Scale Your Deep Learning Training with
  NCCL 2.4" (introduces double-binary trees in NCCL):
  https://developer.nvidia.com/blog/massively-scale-deep-learning-training-nccl-2-4/
- NVIDIA developer blog — "Doubling all2all Performance with NVIDIA Collective
  Communication Library 2.12" (tree/ring/CollNet context):
  https://developer.nvidia.com/blog/doubling-all2all-performance-with-nvidia-collective-communication-library-2-12/
- NVIDIA SHARP documentation (in-network aggregation underpinning CollNet):
  https://docs.nvidia.com/networking/display/sharpv300
- `nccl-tests` repository (performance-sweep harness):
  https://github.com/NVIDIA/nccl-tests
