# exercise-02 — NVL72 Rack-Scale Fabric Read — Solution

## 1. Solution overview

This exercise promotes the learner from an 8-GPU *baseboard* (HGX) view to
a 72-GPU *rack* (NVL72) view. The ask is:

1. Describe what an NVL72 rack is physically — compute trays, switch trays,
   cartridges, and the cabled NVLink backplane.
2. Name the fabric scope: what sits inside the "NVLink domain" vs. what
   crosses the InfiniBand/Ethernet scale-out fabric.
3. Explain how collectives at this scale differ from an 8-GPU baseboard
   (NCCL communicators, NVLink-SHARP, PXN, rail alignment).
4. Call out failure domains and how an operator would see them.

It is a *read* exercise: the learner is not expected to design NVL72 — they
are expected to interpret the published reference and to know where the
seams are between NVIDIA's reference architecture and anything a site
operator has to fill in (power, cooling, PDU, out-of-band, scale-out
Ethernet/InfiniBand).

## 2. Implementation — worked answer

### 2.1 What an NVL72 rack is

An NVIDIA GB200 NVL72 rack contains **72 Blackwell GPUs** and **36 Grace
CPUs**, grouped as 36 compute trays (each with two Blackwell GPUs and one
Grace CPU on a single "GB200 Superchip" module) and a set of NVLink
switch trays. All 72 GPUs sit inside **one NVLink domain**: any GPU in
the rack can reach any other GPU over NVLink 5 through the rack's
NVSwitch tier, without crossing PCIe or an external network.

Per the NVIDIA GB200 NVL72 configuration published on
<https://www.nvidia.com/en-us/data-center/gb200-nvl72/>, the rack contains
**nine NVLink Switch trays, each holding two fourth-generation NVSwitch
ASICs** (18 NVSwitch chips per rack). Every Blackwell GPU drives 18 NVLink 5
lanes (1.8 TB/s bidirectional aggregate per GPU) into that switch tier,
giving an all-to-all NVLink domain across all 72 GPUs. Always re-check the
specific per-rack numbers against the current datasheet at design time, since
NVIDIA has adjusted wording across successive publications.

Physically, the GPU-to-switch cabling is done over a **copper NVLink
spine** running along the rear of the rack. This is why NVL72 is a
rack-scale product and not a pod-scale one: the copper budget caps
the domain at (practically) a single rack.

Two higher-level reference products build on NVL72:

- **GB200 NVL72** — one rack, one NVLink domain, 72 GPUs.
- **GB200 SuperPOD / multi-rack** — multiple NVL72 racks interconnected
  by InfiniBand (ConnectX-7 / ConnectX-8 + Quantum-X800) or Spectrum-X
  Ethernet; **InfiniBand or Ethernet crosses rack boundaries, NVLink
  does not.**

### 2.2 Fabric scope — what is "inside" vs. "outside" the NVLink domain

| Scope | Interconnect | Protocol | Scales to |
|---|---|---|---|
| Within a Blackwell die pair (one GB200 Superchip) | C2C (NVLink-C2C) between Grace and Blackwell | NVLink-C2C | 1 Grace + 2 Blackwell |
| Within an NVL72 rack | NVLink 5 over NVSwitch tier via rack spine | NVLink / NVSwitch | 72 GPUs |
| Across NVL72 racks (scale-out) | InfiniBand (Quantum-X800) or Spectrum-X Ethernet via per-GPU NICs | RoCEv2 or IB verbs over GPUDirect RDMA | Thousands of GPUs |
| Storage plane | Separate NICs, typically Ethernet/IB to a parallel filesystem | Varies (NFSoRDMA, RoCEv2, NVMe-oF) | Site scale |

The practical implication: **inside the rack, collectives can treat
all 72 GPUs as peers**; across racks, the collective has to be
scheduled so that cross-rack traffic goes through the scale-out
fabric, ideally using PXN-style rail alignment.

### 2.3 Collective behaviour at rack scale

Inside an NVL72 domain, NCCL sees all 72 GPUs as a single NVLink-reachable
group. Practical consequences for the learner to state:

- **All-reduce bandwidth is NVLink-bound, not IB-bound**, as long as
  the communicator fits in the rack. The NVSwitch tier is the
  bottleneck, not the scale-out NIC.
- **NVLink-SHARP** (in-network reduction on NVSwitch) can be used for
  reductions; this reduces the data moved across the fabric for
  allreduce by roughly half versus a pure ring, and is exposed by
  recent NCCL releases.
- **PXN (PCI × NVLink)**: for *cross-rack* collectives, NCCL routes
  data from GPU to rail-aligned NIC via NVLink, then out of the rack
  on the NIC that belongs to the destination rail. The learner should
  point out that PXN only buys anything if NICs are rail-aligned.
- **Communicator split**: it is common to split communicators so that
  one subcommunicator stays rack-local (NVLink) and a second
  subcommunicator aggregates across racks (IB/Ethernet). Tensor
  Parallelism (TP) is usually kept inside NVLink; Data Parallelism
  (DP) crosses racks.

### 2.4 Failure domains — what fails as a unit

| Domain | What fails as a unit | Blast radius |
|---|---|---|
| Compute tray (one GB200 Superchip) | 1 Grace + 2 Blackwell GPUs | 2 GPUs offline; rack is still usable |
| NVSwitch tray | Fraction of rack NVLink bisection | NVLink BW degrades for the whole rack; collective BW drops |
| Rack NVLink spine | Entire NVLink domain | All 72 GPUs lose NVLink; fallback is NIC-only, which is far slower for intra-rack collectives |
| Rack PDU / cooling | Entire rack | 72 GPUs offline |
| Scale-out ToR / rail switch | One rail of the scale-out fabric | Cross-rack collectives degrade or fail for that rail |

What the operator sees:

- Rack-local NVLink degradation → Fabric Manager alerts + `nvidia-smi
  topo -m` showing reduced `NV<N>` lane counts across affected GPU rows.
- Rack spine failure → NVLink training errors across many switches at
  once; Fabric Manager fails partitioning.
- Cross-rack issue → No NVLink alarms, but NCCL cross-rack bandwidth
  (IB/Ethernet) collapses; MLNX/UFM or Spectrum-X telemetry shows the
  rail that went down.

### 2.5 What the learner is *not* expected to design

NVL72 arrives as a reference architecture. A site AI-network engineer:

- **Owns**: scale-out fabric design (IB or Spectrum-X Ethernet),
  per-GPU NIC placement for rail alignment, cross-rack cabling,
  storage fabric, DCGM / fabric telemetry integration, incident
  response runbooks.
- **Consumes, does not redesign**: intra-rack NVLink spine, NVSwitch
  layer, Fabric Manager partitioning, the cartridge/compute-tray
  mechanical design, copper backplane.

A good solution writes this boundary down explicitly, because it is
the single most common scoping mistake on real deployments.

## 3. Validation steps

1. Show that the aggregate intra-rack NVLink bandwidth claimed by the
   solution matches what is in the current GB200 NVL72 datasheet on
   `docs.nvidia.com` / `www.nvidia.com/en-us/data-center/gb200-nvl72/`.
2. For any specific number used (GPU count, switch count, tray count,
   per-link BW), verify against the official datasheet. If a figure
   cannot be confirmed at the time of writing, leave a dated
   open-question note pointing at the specific datasheet section
   rather than invent a value.
3. Walk the fabric-scope table against NVIDIA's Reference Architecture
   docs for GB200 SuperPOD — the key invariant is
   **NVLink ≤ one rack; everything cross-rack is IB or Ethernet.**
4. On a reference NVL72 in the lab, confirm `nvidia-smi topo -m` shows
   all 72 GPUs as `NV<N>`-connected and that Fabric Manager reports
   "all GPUs and NVSwitches successfully configured".

## 4. Rubric / review checklist

| # | Criterion | Weight |
|---|---|---|
| R1 | Correctly describes NVL72 as 72 GPUs + 36 Grace CPUs in one NVLink domain, one rack | 15% |
| R2 | Draws the fabric-scope table (C2C / NVLink / IB or Ethernet / storage) with the right boundaries | 20% |
| R3 | Identifies collective-level consequences (NVLink-SHARP, PXN, TP-inside / DP-across) | 15% |
| R4 | Enumerates ≥4 failure domains with blast radius and operator-visible signal | 20% |
| R5 | Separates what the AI-network engineer *designs* vs. what they *consume* from NVIDIA's RA | 15% |
| R6 | Cites GB200 NVL72 datasheet / NVIDIA RA, not blog posts | 10% |
| R7 | Honestly marks any number not confirmed in the current datasheet at the time of writing with a dated open-question note rather than guessing | 5% |

Pass threshold: 75% (this is a *read* exercise; higher bar than a
design brainstorm).

## 5. Common mistakes

- **Claiming NVLink extends across racks.** It does not, on
  production GB200 NVL72. Multi-rack training uses InfiniBand or
  Ethernet, with NVLink confined to one rack.
- **Using 8-GPU baseboard intuition.** On an 8-GPU HGX H100 the
  NVLink domain and the physical chassis are the same thing; on
  NVL72 the NVLink domain is a *rack*, and the compute tray is a
  smaller unit. Confusing these produces bad blast-radius numbers.
- **Over-scoping the role.** Thinking the AI-network engineer
  designs the NVLink spine, NVSwitch trays, or compute-tray layout.
  Those are fixed by NVIDIA's reference architecture; the role owns
  the scale-out fabric, NIC placement, and operability.
- **Forgetting storage.** A rack-scale fabric read that ignores the
  storage NICs misses one of the three major fabric planes (NVLink,
  scale-out, storage).
- **Hard-coding numbers from a mid-generation marketing deck.**
  Specifications for a pre-GA platform have drifted repeatedly; cite
  the current datasheet and mark anything you cannot pin.

## 6. References

- NVIDIA GB200 NVL72 product page —
  <https://www.nvidia.com/en-us/data-center/gb200-nvl72/>
- NVIDIA Blackwell architecture materials — <https://docs.nvidia.com/>
- NVIDIA Grace Blackwell Superchip documentation — <https://docs.nvidia.com/>
- NVIDIA Collective Communications Library (NCCL) documentation,
  including NVLink-SHARP and PXN — <https://docs.nvidia.com/deeplearning/nccl/>
- NVIDIA Fabric Manager User Guide — <https://docs.nvidia.com/datacenter/tesla/fabric-manager-user-guide/>
- NVIDIA NVLink / NVSwitch overview —
  <https://www.nvidia.com/en-us/data-center/nvlink/>
- OWASP ML Security Top 10 — <https://owasp.org/www-project-machine-learning-security-top-10/>
- MITRE ATLAS — <https://atlas.mitre.org/>
- NIST AI Risk Management Framework — <https://www.nist.gov/itl/ai-risk-management-framework>
