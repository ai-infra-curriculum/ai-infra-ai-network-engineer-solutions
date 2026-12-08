# exercise-01 — NVLink and NVSwitch Topology Drill — Solution

## 1. Solution overview

The learner is handed an HGX-class 8-GPU node (A100 or H100 generation) and asked
to:

1. Enumerate how many NVLink lanes leave each GPU, and at what per-link rate.
2. Describe how NVSwitch collapses that point-to-point mesh into a
   full-bandwidth, non-blocking all-to-all fabric inside the node.
3. Reason about the failure modes (lane/port degradation, switch failure, mixed
   generation) and how the operator would see them in `nvidia-smi` and
   `nvswitch-audit` output.

This is a *design/read* exercise. The grader is checking that the learner can
map NVIDIA's published topology onto what the OS actually shows and can
articulate the difference between a **point-to-point NVLink mesh** (DGX-1
Pascal/Volta era) and a **switched NVLink fabric** (HGX A100/H100, GB200 NVL72).

## 2. Implementation — worked answer

### 2.1 Per-GPU NVLink budget

| Generation (GPU) | NVLink gen | Links per GPU | Per-link BW (bidirectional) | Aggregate per GPU (bidirectional) |
|---|---|---|---|---|
| A100 (HGX-A100 8-way) | NVLink 3 | 12 | 50 GB/s | 600 GB/s |
| H100 (HGX-H100 8-way) | NVLink 4 | 18 | 50 GB/s | 900 GB/s |
| B200 / GB200 (NVL72) | NVLink 5 | 18 | 100 GB/s | 1800 GB/s |

All three rows are the **bidirectional** aggregate — i.e. sum of send + receive.
Half of that number is the per-direction peak. Learners often quote the
bidirectional figure as if it were unidirectional; dock points for that.

Sources: NVIDIA NVLink product page
(<https://www.nvidia.com/en-us/data-center/nvlink/>), H100 and GB200
architecture whitepapers published on <https://docs.nvidia.com/>.

### 2.2 How NVSwitch turns the mesh into an all-to-all

In a DGX-1 / HGX-P100 era box, each GPU's NVLinks are wired directly to a
subset of peers (the "hypercube mesh"). Any pair of GPUs that is *not* a direct
neighbour has to multi-hop through another GPU, and the bisection bandwidth is
much lower than the per-GPU peak.

NVSwitch replaces that mesh with a crossbar: every NVLink leaving a GPU
terminates on an NVSwitch port, and the NVSwitch crossbar can route a frame
from any source port to any destination port at full line rate. In an 8-GPU
HGX H100 baseboard the eighteen NVLink 4 lanes from each of the 8 GPUs land on
four NVSwitch 3 ASICs, giving every GPU-to-GPU pair a **non-blocking** path at
the full 900 GB/s bidirectional aggregate.

In a GB200 NVL72 rack, the switched fabric is extended beyond the chassis
through a set of external NVSwitch trays (the "NVLink Switch System"), so all
72 Blackwell GPUs share one NVLink domain. Per NVIDIA's published GB200 NVL72
configuration, each rack holds **nine NVLink Switch trays with two
fourth-generation NVSwitch ASICs per tray** (18 NVSwitch chips total), and each
Blackwell GPU wires 18 NVLink 5 lanes into that switch tier for a 1.8 TB/s
bidirectional per-GPU aggregate. Always re-check the current datasheet on
<https://www.nvidia.com/en-us/data-center/gb200-nvl72/> and the Blackwell
architecture materials on <https://docs.nvidia.com/> before quoting these
specifics in a design review — wording has been tightened across NVIDIA
publications since initial announcement.

### 2.3 What the OS actually shows

On an HGX H100 node a healthy operator check looks like this (abbreviated):

```
$ nvidia-smi topo -m
     GPU0 GPU1 GPU2 GPU3 GPU4 GPU5 GPU6 GPU7
GPU0  X   NV18 NV18 NV18 NV18 NV18 NV18 NV18
GPU1 NV18  X   NV18 NV18 NV18 NV18 NV18 NV18
...
```

Every off-diagonal cell reads `NV18`, meaning "18 NVLink 4 lanes between this
pair, all up". That is the signature of a healthy switched fabric: every pair
sees the *same* NVLink count, because every pair goes through NVSwitch and the
crossbar presents the full link count to each peer.

If instead you see a mix of `NV18`, `NV9`, `NV2`, or `PHB`/`SYS` between pairs,
the fabric has degraded — lanes have dropped, one of the switches has failed,
or you have landed back on a PCIe/CPU path.

Complementary checks:

- `nvidia-smi nvlink -s` — per-link status (Active / Inactive / Error).
- `nvidia-smi nvlink -e` — per-link CRC and replay error counters.
- Fabric Manager logs (`/var/log/fabricmanager.log`) — switch init, port
  training, and partitioning for MIG/MGPU-VM setups.

### 2.4 Failure-mode reasoning

| Symptom in `nvidia-smi topo -m` | Likely cause | Where to look next |
|---|---|---|
| Entire row/column drops a lane count by a consistent amount | A single NVSwitch port is down, affecting that GPU across all peers | Fabric Manager log, SMBPBI on the baseboard |
| Only one *pair* of GPUs shows reduced link count | Per-lane training fault or cabling (rare on baseboard, common on externally-cabled NVLink) | `nvidia-smi nvlink -s` on both endpoints; CRC counters |
| All peers show `PIX` or `SYS` instead of `NV*` | Fabric Manager failed to initialise, or GPUs are PCIe-only SKUs | `systemctl status nvidia-fabricmanager`; verify SKU is HGX, not PCIe add-in card |
| Mixed `NV18` / `NV9` within a single pair | Unsupported generation mix, or an A100 inserted into an H100 baseboard carrier | Verify SKU / VBIOS; NVLink generations are not mix-and-match |

### 2.5 Decision rationale

The reason platform engineers care about this read goes beyond raw bandwidth:

- **Collectives rely on symmetry.** NCCL's NVLink-SHARP and ring/tree
  collectives assume every peer-to-peer link is the same width. A
  silent single-lane drop can turn a non-blocking all-reduce into a
  bottlenecked one at the slowest peer, which looks like generalised
  performance regression rather than a hardware fault.
- **Capacity planning.** A design that only adds up aggregate
  bandwidth misses that NVSwitch gives you *bisection* at full rate.
  Removing NVSwitch (e.g., on PCIe SKUs, or on partial baseboards)
  changes the usable collective BW by far more than the nominal
  per-GPU figure would suggest.
- **Observability is first-class.** `nvidia-smi topo -m`, NVLink
  status, and Fabric Manager state are the minimum telemetry an AI
  platform must scrape; a working solution should name all three.

## 3. Validation steps

1. On a real HGX H100 (or A100) node, run `nvidia-smi topo -m` and confirm
   the full off-diagonal shows `NV18` (H100) or `NV12` (A100).
2. Run `nvidia-smi nvlink -s` and verify every link reports `Up` and the
   expected generation and rate.
3. Run `systemctl status nvidia-fabricmanager` and tail
   `/var/log/fabricmanager.log` — expect "Successfully configured all the
   available GPUs and NVSwitches" on boot.
4. Run `nvbandwidth` (or `p2pBandwidthLatencyTest` from CUDA samples) and
   confirm the measured peer-to-peer bandwidth is within ~5% of the peer-to-peer
   theoretical for the installed generation.
5. If the node is not available, the learner should still be able to produce
   the table in §2.1 and the `nvidia-smi topo -m` schematic in §2.3 from the
   published whitepaper.

## 4. Rubric / review checklist

| # | Criterion | Weight |
|---|---|---|
| R1 | Correct NVLink generation table (links/GPU, per-link BW, aggregate), with bidirectional clearly labelled | 20% |
| R2 | Correct distinction between point-to-point mesh and switched NVSwitch fabric; mentions bisection bandwidth | 15% |
| R3 | Correct sample `nvidia-smi topo -m` output and interpretation of the `NV<N>` values | 15% |
| R4 | Names Fabric Manager and at least two `nvidia-smi nvlink` subcommands | 10% |
| R5 | Articulates ≥3 failure modes and how each shows up in telemetry | 20% |
| R6 | Mentions why symmetry matters for collectives (NCCL, ring/tree, SHARP) | 10% |
| R7 | Ties claim-level numbers to NVIDIA whitepapers or `docs.nvidia.com`, not to blog posts or hearsay | 10% |

Pass threshold: 70%. Below that, send back for revision with the specific
rubric lines they missed.

## 5. Common mistakes

- **Confusing bidirectional and unidirectional** NVLink numbers (900 GB/s on
  H100 is *bidirectional* aggregate; per-direction is ~450 GB/s). This single
  slip propagates into every downstream capacity calculation.
- **Assuming NVSwitch exists on PCIe SKUs.** The PCIe H100 add-in card
  exposes NVLink only as point-to-point bridges across pairs of cards, not a
  switched fabric. `nvidia-smi topo -m` on such a system shows `NV<N>` only
  between bridge-mated pairs and `PIX`/`PHB`/`SYS` everywhere else.
- **Treating `NV18` as "18 GB/s"** — the `N` in `NV<N>` is the number of
  *active NVLink lanes* between the two endpoints, not a bandwidth.
- **Ignoring Fabric Manager.** On HGX systems with NVSwitch, the OS cannot
  bring up NVLink on its own; `nvidia-fabricmanager` must be running. A stopped
  service produces a silently-degraded box — GPUs train but NVSwitch doesn't
  configure, and traffic falls back to PCIe.
- **Mixing generations.** NVLink generations are not interoperable; an A100
  carrier on an H100 baseboard will not train links. Call this out explicitly.
- **Citing vendor marketing slides instead of the architecture whitepaper.**
  Point the learner at the H100 / GB200 architecture whitepapers published
  under `docs.nvidia.com`; marketing decks have been inconsistent across
  revisions.

## 6. References

- NVIDIA NVLink product/overview page —
  <https://www.nvidia.com/en-us/data-center/nvlink/>
- NVIDIA technical documentation portal (architecture whitepapers for
  A100, H100, and GB200) — <https://docs.nvidia.com/>
- NVIDIA Fabric Manager User Guide — <https://docs.nvidia.com/datacenter/tesla/fabric-manager-user-guide/>
- NVIDIA System Management Interface (`nvidia-smi`) reference —
  <https://docs.nvidia.com/deploy/nvidia-smi/>
- OWASP ML Security Top 10 — <https://owasp.org/www-project-machine-learning-security-top-10/>
  (not directly used; cited here because it is on the module's allowed
  reference list and may be relevant for downstream multi-tenant modules)
- MITRE ATLAS — <https://atlas.mitre.org/>
- NIST AI Risk Management Framework — <https://www.nist.gov/itl/ai-risk-management-framework>
