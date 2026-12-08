# Exercise 01 — AI-Cluster Fabric Stack Diagram — Reference Solution

## 1. Solution overview

The deliverable is a layered diagram of the networks that connect a modern GPU cluster, with each layer annotated by: (a) link technology and typical speed order, (b) the traffic class it carries, (c) the primary hardware boundary it crosses, and (d) who owns it in a typical operations model. The diagram's purpose is to let a new AI Network Engineer orient quickly: *which fabric breaks when a given symptom appears, and which team owns the fix*.

A correct answer separates **four to five distinct fabrics** rather than drawing "the network" as one cloud:

1. **Intra-node GPU fabric** — GPU↔GPU inside a server (e.g., NVLink, NVSwitch). Carries tensor-parallel and some pipeline-parallel traffic.
2. **Intra-node host fabric** — PCIe between GPU, NIC, CPU, and storage controllers. Hosts GPUDirect RDMA and GPUDirect Storage paths.
3. **Scale-out compute fabric (back-end)** — RDMA fabric between nodes (InfiniBand or RoCEv2 Ethernet). Carries collective traffic (all-reduce, all-gather, reduce-scatter) and point-to-point data-parallel traffic.
4. **Storage fabric** — Reaches parallel/object storage from compute nodes. May be the same physical fabric as #3 (shared) or a dedicated fabric (isolated).
5. **Front-end / management fabric** — Operator SSH, scheduler control plane, image pulls, telemetry, DNS, identity. Almost always separate from #3/#4.

The diagram is what distinguishes roles: the AI Network Engineer owns #1 participation (NIC side), #3, and #4. The platform/compute team owns #2 end-host tuning; the SRE/corp-IT team owns #5. This maps directly into [[exercise-03-role-scope-and-deferral-contract]].

## 2. Worked answer

### 2.1 Canonical layered diagram (ASCII)

```
   ┌──────────────────────────── FRONT-END / MANAGEMENT FABRIC ─────────────────────────────┐
   │  1/10/25 GbE Ethernet · TCP/IP · k8s/Slurm control · SSH · image pulls · identity · DNS │
   │  Owner: SRE / Platform / Corp-IT                                                        │
   └─────────────────────────────────▲──────────────────────────────▲────────────────────────┘
                                     │                              │
   ┌────── NODE A ──────────────┐    │                              │     ┌────── NODE B ──────────────┐
   │  CPU ── PCIe ─┬── NIC ─────┼────┘                              └─────┼── NIC ──┬── PCIe ─── CPU   │
   │               │            │                                         │         │                  │
   │  GPU ── NVLink/NVSwitch ── GPU ── NVLink/NVSwitch ── GPU             │  GPU ─ NVLink/NVSwitch ─ GPU│
   │   │           │           │                                          │   │           │           │
   │   └─ PCIe ────┴── NIC ────┼─────── SCALE-OUT RDMA FABRIC (back-end) ─┼── NIC ──── PCIe ───────┘  │
   │                           │   InfiniBand (IBTA) OR RoCEv2/Ethernet   │                           │
   │                           │   Carries: AllReduce / AllGather / A2A   │                           │
   │                           │   Owner: AI Network Engineer             │                           │
   └───────────────────────────┘                                          └───────────────────────────┘
                                     │                              │
                                     ▼                              ▼
                         ┌───────────────────────── STORAGE FABRIC ─────────────────────────┐
                         │  RDMA to parallel FS / object store · GPUDirect Storage path     │
                         │  May be shared with back-end or isolated plane                   │
                         │  Owner: AI Network Engineer (fabric) + Storage team (filesystem) │
                         └──────────────────────────────────────────────────────────────────┘
```

### 2.2 Per-layer annotation table

| # | Layer | Link tech examples | Typical traffic class | Hardware boundary | Primary owner |
|---|---|---|---|---|---|
| 1 | Intra-node GPU fabric | NVLink, NVSwitch (NVIDIA proprietary) | Tensor-parallel; small-group collectives inside the node | Inside chassis, between GPU modules | AI Network Engineer (link health) + Platform (driver/firmware) |
| 2 | Intra-node host fabric | PCIe (PCI-SIG standard); GPUDirect RDMA / Storage | NIC↔GPU DMA, GPU↔NVMe DMA | Inside chassis, on the motherboard/backplane | Platform / Compute team |
| 3 | Scale-out compute (back-end) | InfiniBand (IBTA); RoCEv2 on Ethernet (IBTA Annex A17) | Inter-node collectives, data-parallel exchange, pipeline stage transfer | Between racks, pods, superpods | AI Network Engineer |
| 4 | Storage fabric | NFS-over-RDMA, parallel FS (e.g., Lustre, GPFS, WEKA, DAOS), GPUDirect Storage | Checkpoint read/write, dataset shards, logs | Between compute pod and storage tier | AI Network Engineer (fabric) + Storage team |
| 5 | Front-end / management | 1/10/25 GbE, standard TCP/IP | Scheduler control, image pulls, operator SSH, metrics scrape, identity | OOB NIC on each node, management switches | SRE / Platform / Corp-IT |

> Specific link-rate numerics (e.g., NVLink generational bandwidth, IB NDR vs. XDR port speeds) should be filled in from the vendor datasheet in use at the learner's organization, with the exact NVIDIA / IBTA spec revision cited before publishing.

### 2.3 Why five layers and not three

A common wrong answer merges #3, #4, and #5 into "the datacenter network." That hides the two decisions that most often matter in an AI-cluster incident:

- **Shared vs. isolated storage fabric.** If #4 shares physical links with #3, a checkpoint storm can starve an all-reduce. The diagram must make that trade-off legible.
- **Back-end RDMA is not the front-end.** The congestion-control and flow-control stack on #3 (lossless Ethernet with PFC/ECN, or IB credit-based flow control) is fundamentally different from TCP-with-drops on #5. Treating them as one fabric leads to tuning advice that is wrong for both.

### 2.4 Traffic-to-fabric mapping (acceptance key)

- **Tensor-parallel exchange within a node** → #1 (NVLink/NVSwitch).
- **Pipeline-parallel stage handoff crossing a node boundary** → #3 (back-end RDMA).
- **Data-parallel all-reduce across the job** → #3.
- **Dataset / checkpoint I/O** → #4 (with GPUDirect Storage traversing #2 internally).
- **Prometheus scrape of the NIC counters** → #5.

## Implementation

To produce the deliverable:

1. **Start from the five-layer skeleton** in section 2.1 as a template; do not draft from scratch. Keep the layer count explicit — collapsing layers is the most common source of downstream error.
2. **Fill vendor and link-rate numerics last.** Pull them from the organization's current gear datasheets and the IBTA / IEEE / PCI-SIG spec revisions you are targeting. Mark any cell you cannot cite as a parameter rather than inventing a value.
3. **Overlay ownership** (section 2.2) using the role contract from [[exercise-03-role-scope-and-deferral-contract]]. Every layer gets exactly one primary owner; disputed layers block publication until resolved.
4. **Run the traffic-to-fabric test** (section 2.4) against the diagram before publishing. If a traffic class cannot be traced to a single layer, the diagram is incomplete.
5. **Publish as two artifacts:** the layered diagram (SVG/PNG) and the annotation table (markdown). Keep them side by side in the repo so one cannot drift from the other.

## 3. Validation steps

A reviewer validates a learner's diagram by stepping through this checklist against the learner's artifact:

1. **Layer count.** Diagram shows at least four distinct fabrics (scale-up, scale-out, storage, front-end). Intra-node PCIe is called out even if drawn implicitly.
2. **Ownership labels.** Each layer names a responsible team and the label matches the organization's actual op model (document the assumption if hypothetical).
3. **Traffic-to-fabric mapping.** Learner can answer "where does an all-reduce flow?" and "where does a checkpoint write flow?" by pointing at the diagram.
4. **Isolation posture.** Diagram makes explicit whether storage shares the back-end fabric or has its own plane.
5. **No invented numbers.** Any quoted link rate traces to a vendor datasheet or IBTA/IEEE spec, otherwise is marked as parameter rather than fact.
6. **Front-end callout.** Management fabric is drawn separately from back-end; learner can explain why that separation matters (blast radius, security, congestion isolation).

## 4. Rubric / review checklist

| Criterion | 0 — missing | 1 — partial | 2 — complete |
|---|---|---|---|
| Separates intra-node vs. inter-node fabrics | Drawn as a single "network" | Shows two layers but conflates PCIe and NVLink | Clearly distinguishes NVLink/NVSwitch (scale-up) from PCIe (host fabric) |
| Shows back-end RDMA fabric distinct from front-end | Only one Ethernet fabric | Mentions RDMA but no separation | Distinct back-end (IB or RoCEv2) with called-out flow-control posture |
| Addresses storage fabric | Not shown | Shown but not labeled shared/isolated | Shown and the shared-vs-isolated choice is explicit |
| Role ownership annotated per layer | None | Only a subset | Every layer has an owner; matches deferral contract |
| Traffic-class mapping | No mapping | Partial | At least three traffic classes mapped to the correct layer |
| Grounded references | None or invented numbers | Mix of cited and uncited | All quoted specs trace to IBTA / IEEE / PCI-SIG / vendor datasheet, or are marked as parameters |

**Passing bar:** ≥ 9 / 12 and no criterion scored 0.

## 5. Common mistakes

- **Treating NVLink and PCIe as one fabric.** They have different topologies (switched mesh vs. tree), different owners, and different failure signatures.
- **Drawing storage as "just NFS."** The GPUDirect Storage path touches PCIe, the back-end NIC, and the storage target — the diagram has to show that it crosses layers.
- **Omitting the front-end.** Learners trained on HPC sometimes assume "there is only the fabric." In a production AI cluster, the control-plane / management network is a separate blast domain and owning its boundary is a prereq for incident response.
- **Hard-coding a vendor.** A reference diagram should name the role of each layer (scale-up GPU fabric, scale-out RDMA fabric) before naming a vendor's product. Vendor-specific diagrams belong in a second pass.
- **Inventing bandwidth numbers.** Line rates are versioned by IBTA / IEEE / vendor; cite the spec revision or leave as a parameter.

## 6. References

- **InfiniBand Trade Association (IBTA)** — primary standard for InfiniBand architecture and for RoCEv2 (Annex A17 to the IBTA spec). <https://www.infinibandta.org/>
- **IEEE 802.1** — Ethernet bridging standards, including 802.1Qbb (PFC) and 802.1Qau (QCN) used by lossless-Ethernet AI fabrics. <https://1.ieee802.org/>
- **IETF RFC 3168** — The Addition of Explicit Congestion Notification (ECN) to IP. Foundation for DCQCN-style RoCEv2 congestion control. <https://www.rfc-editor.org/rfc/rfc3168>
- **PCI-SIG** — PCI Express specifications; host fabric baseline for GPUDirect RDMA and GPUDirect Storage. <https://pcisig.com/specifications>
- **Ultra Ethernet Consortium (UEC)** — industry consortium defining an AI/HPC-oriented Ethernet transport. <https://ultraethernet.org/>
- **NIST AI RMF** — context for how network reliability and observability feed into AI system risk management. <https://www.nist.gov/itl/ai-risk-management-framework>
- Vendor reference architectures (NVIDIA DGX / HGX documentation, Arista / NVIDIA Spectrum-X design guides, HPE Slingshot docs) — consult for exact link rates, topology templates, and recommended cable plans. Anchor each diagram claim about a specific vendor platform to that vendor's current published reference architecture before including the platform in the deliverable.
