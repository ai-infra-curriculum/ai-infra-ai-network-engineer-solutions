# exercise-05 — AMD Infinity Fabric Compare-Point — Solution

## 1. Solution overview

This is a comparative *read* exercise. The learner is asked to take the
NVIDIA NVLink / NVSwitch mental model from the first four exercises and
apply it to AMD's **Infinity Fabric / xGMI** interconnect on the Instinct
MI300X and MI325X generation. The deliverable is:

1. A side-by-side table of per-GPU bandwidth and topology.
2. An explanation of how AMD's 8-GPU platform realises an all-to-all
   without an "NVSwitch equivalent" — i.e. point-to-point xGMI mesh
   vs. a switched fabric.
3. A list of software-stack differences the learner has to carry
   through: ROCm vs. CUDA, RCCL vs. NCCL, Infinity Fabric vs. NVLink
   telemetry, and the lack (today) of an AMD rack-scale product
   matching GB200 NVL72.
4. A reasoned "when would I pick which" note.

This is a *compare-point*, not an advocacy exercise. The rubric rewards
even-handed comparison grounded in AMD and NVIDIA official
documentation, not vendor marketing.

## 2. Implementation — worked answer

### 2.1 What "Infinity Fabric" means

AMD uses **Infinity Fabric** as an umbrella brand for a family of
interconnects:

- **Infinity Fabric On-Package (IFOP)** — the data fabric *inside* an
  EPYC CPU or an Instinct GPU, between chiplets.
- **Infinity Fabric Inter-Socket (IFIS)** — CPU socket-to-socket.
- **Infinity Fabric Links / xGMI** — GPU-to-GPU and GPU-to-CPU external
  links on Instinct accelerators. This is the one that corresponds
  functionally to NVLink.
- **Infinity Architecture** — the overall coherent-memory umbrella
  including xGMI, CCIX, and (with MI300A) coherent CPU-GPU memory via
  the APU package.

In this exercise, when we say "Infinity Fabric" we mean **xGMI** — the
GPU-to-GPU inter-chip link — unless called out otherwise.

### 2.2 Per-GPU interconnect (MI300X and MI325X generation)

| Dimension | NVIDIA H100 (HGX 8-way) | NVIDIA B200 / GB200 (NVL72) | AMD MI300X (8-GPU platform) | AMD MI325X |
|---|---|---|---|---|
| GPU-to-GPU interconnect | NVLink 4 via NVSwitch 3 crossbar | NVLink 5 via rack-scale NVSwitch | Infinity Fabric (xGMI) — point-to-point mesh | Infinity Fabric (xGMI) — point-to-point mesh |
| Peak per-GPU interconnect BW (bidirectional aggregate) | 900 GB/s | 1,800 GB/s | ~896 GB/s* | ~896 GB/s* |
| Switched or point-to-point? | **Switched** (NVSwitch) | **Switched** (NVSwitch tier) | **Point-to-point** (every pair of 8 GPUs cabled directly) | **Point-to-point** |
| Max single-domain GPUs | 8 (HGX H100) / 72 (NVL72) | 72 | 8 (OAM / UBB platform) | 8 |
| Host CPU interconnect | PCIe Gen5 x16 per GPU | PCIe Gen5 x16; plus NVLink-C2C to Grace on GB200 | PCIe Gen5 x16 per GPU | PCIe Gen5 x16 per GPU |
| NIC path | PCIe Gen5 x16 per rail-aligned NIC | PCIe Gen5 x16 (next-gen Gen6 announced) | PCIe Gen5 x16 per rail-aligned NIC | PCIe Gen5 x16 per rail-aligned NIC |

*The MI300X bidirectional aggregate xGMI bandwidth of ~896 GB/s is the
figure AMD cites in the MI300X datasheet (7 xGMI links × ~128 GB/s
bidirectional each). AMD has adjusted the exact per-link lane count and
bidirectional-rate wording across successive datasheet revisions; always
re-check against the current MI300X / MI325X datasheet published on
<https://www.amd.com/en/products/accelerators/instinct> before quoting
specific numbers downstream.

### 2.3 Topology: how 8 MI300X GPUs reach each other

In an AMD Instinct MI300X 8-GPU reference platform, the OAM (OCP
Accelerator Module) baseboard connects **every pair of the 8 GPUs**
directly over one or more xGMI links. There is no AMD device playing
the role of NVSwitch — the fabric is a **fully-connected
point-to-point mesh** inside the baseboard.

Consequences the learner must call out:

- **No "switch tier"**: all eight ports on each GPU are consumed by
  the mesh. Adding a 9th GPU is not a question of adding a switch
  port — it is architecturally not supported in a single domain.
- **Bisection bandwidth differs from a switched fabric**. In a
  fully-connected 8-node mesh, any pair gets 1/7 of each node's
  aggregate xGMI BW, matching a switched-crossbar peer-pair figure
  for the same number of nodes; the difference shows up when you
  try to scale.
- **No rack-scale equivalent to NVL72 today.** As of 2026, cross-chassis
  scale-out on AMD Instinct platforms is RoCEv2 or InfiniBand via the
  per-GPU NICs — Infinity Fabric does not extend beyond the 8-GPU OAM
  baseboard. Track AMD's roadmap announcements on
  <https://www.amd.com/en/products/accelerators/instinct> for any
  future multi-chassis Instinct fabric product.

### 2.4 Software-stack mapping

| Concept | NVIDIA | AMD | Notes |
|---|---|---|---|
| Driver / runtime | CUDA | ROCm (HIP) | HIP lets you port CUDA with minimal syntactic change, but performance tuning differs |
| GPU vendor collective library | NCCL | RCCL | RCCL is API-compatible with NCCL; selects xGMI paths instead of NVLink |
| GPU topology introspection | `nvidia-smi topo -m`, `nvidia-smi nvlink` | `rocm-smi --showtoponuma --showtopobandwidth --showtopoweight` | Not 1:1; AMD uses `rocm-smi` + `rocminfo` |
| Fabric manager | `nvidia-fabricmanager` (NVSwitch systems) | n/a for pure xGMI mesh; ROCm System Mgmt | AMD MI300X 8-way does not need a separate fabric manager because there is no switch tier |
| Low-level perf | `nvbandwidth`, `p2pBandwidthLatencyTest` | `rocm-bandwidth-test`, `transferBench` | Semantically similar |
| GPUDirect RDMA | `nvidia_peermem` + GPUDirect RDMA driver API | ROCm PeerDirect / Dmabuf-based GDR | AMD modern GDR uses dmabuf-based paths; integration with ConnectX NICs is supported by MLNX_OFED / DOCA builds |
| Coherent CPU-GPU memory | Grace+Hopper, Grace+Blackwell via NVLink-C2C | MI300A (coherent APU) via Infinity Architecture | MI300A is the single closest NVIDIA compare-point to a Grace Hopper Superchip |

### 2.5 "When would I pick which?"

Scope the comparison to the AI-network engineer's job, not vendor
preference:

- **Need rack-scale single NVLink domain today?** NVIDIA GB200
  NVL72 is unique; AMD has no shipping equivalent at rack scope.
- **Need an 8-GPU node that fits in a standard chassis with an
  existing OCP OAM platform?** Both NVIDIA HGX H100 and AMD
  MI300X 8-way slot in; fabric-level operability is similar at
  this scale.
- **Have standardised on ROCm or CUDA?** Toolchain gravity usually
  dominates. Collective libraries (NCCL vs. RCCL) are API-compatible
  but tuning and profiling tools diverge.
- **Need very large per-GPU HBM?** This has shifted repeatedly
  between generations; verify in each product's datasheet rather
  than hard-coding, since memory sizes change per refresh.
- **Fabric telemetry integration**: NVIDIA has a long history with
  DCGM / NVSM / Fabric Manager; AMD's equivalents are ROCm SMI
  Library and amd-smi. Integration maturity into your platform's
  existing scrapers (Prometheus, OpenTelemetry) is a real
  consideration and should be on the design scorecard.

This is a *should-be-even-handed* section. Mark down any answer that
reads as a sales pitch for either vendor.

## 3. Validation steps

1. Walk every row in §2.2 against the current MI300X / MI325X
   datasheet published on <https://www.amd.com/en/products/accelerators/instinct>
   and the current HGX H100 and GB200 NVL72 datasheets on
   <https://www.nvidia.com/>.
2. On a real MI300X 8-GPU node (if available), run:

   ```bash
   rocm-smi --showtopo
   rocm-smi --showtopobandwidth
   rocm-smi --showtoponuma
   ```

   Confirm that every GPU pair reports a non-zero xGMI bandwidth (full
   mesh signature). Pairs reporting only PCIe are an indicator of
   platform mis-config.
3. Run `rocm-bandwidth-test` to measure peer-to-peer xGMI bandwidth
   and confirm it is within ~5% of the datasheet figure.
4. For the NIC/GDR side on AMD, confirm `dmabuf`-based GDR is
   available (MLNX_OFED / DOCA release notes are the authoritative
   source) and reproduce an `ib_write_bw` run analogous to exercise-04.
5. For the comparative table: open both vendors' official datasheets
   in the review; any number without a datasheet backing should be
   marked as an open-source question with a dated pointer to the
   datasheet section rather than guessed.

## 4. Rubric / review checklist

| # | Criterion | Weight |
|---|---|---|
| R1 | Distinguishes xGMI (external, GPU-GPU) from the broader "Infinity Fabric" family | 10% |
| R2 | Comparative table filled in with current, cited figures for H100 / B200 / NVL72 / MI300X / MI325X | 25% |
| R3 | Correctly describes AMD 8-GPU platform as a *point-to-point* mesh (no NVSwitch equivalent) | 15% |
| R4 | Software-stack mapping table (CUDA↔ROCm, NCCL↔RCCL, nvidia-smi↔rocm-smi, nvbandwidth↔rocm-bandwidth-test, nvidia_peermem↔dmabuf GDR) | 20% |
| R5 | Even-handed "when would I pick which" section — no vendor advocacy | 10% |
| R6 | Honest flagging of unverified numbers with a dated open-source pointer rather than invented figures | 10% |
| R7 | Cites AMD, NVIDIA, and PCI-SIG official sources — not blog posts | 10% |

Pass threshold: 75%.

## 5. Common mistakes

- **Treating "Infinity Fabric" as a single thing.** It is a family:
  intra-package (IFOP), inter-socket (IFIS), and GPU-to-GPU (xGMI).
  Pin which one you mean.
- **Assuming an NVSwitch equivalent.** AMD's 8-GPU platform is a
  fully-connected point-to-point xGMI mesh; there is no in-platform
  "switch" box. This changes bisection reasoning, failure domains,
  and scale-up options.
- **Assuming RCCL has feature parity with NCCL on every path.**
  RCCL is API-compatible but tuning (buffer sizes, algorithms,
  SHARP-equivalent) and some features lag NCCL in specific releases.
  Benchmark on the actual version you will deploy.
- **Comparing across generations.** It is common for comparative
  tables to mix "last-gen AMD vs. current-gen NVIDIA" or vice versa.
  Pin the exact SKU and date of the comparison.
- **Confusing MI300X with MI300A.** MI300X is the pure GPU; MI300A
  is the APU (CPU+GPU in one package, coherent memory). Different
  design points.
- **Taking numbers from a slide deck.** AMD and NVIDIA both publish
  authoritative datasheets; use those, and if you cannot find a
  specific figure in a dated datasheet, flag the gap with a dated
  open-source pointer instead of substituting a slide-deck number.

## 6. References

- AMD Instinct accelerators —
  <https://www.amd.com/en/products/accelerators/instinct>
- AMD Instinct MI300X product page —
  <https://www.amd.com/en/products/accelerators/instinct/mi300/mi300x.html>
- AMD ROCm documentation — <https://rocm.docs.amd.com/>
- AMD RCCL — <https://github.com/ROCm/rccl>
- AMD `rocm_bandwidth_test` —
  <https://github.com/ROCm/rocm_bandwidth_test>
- NVIDIA NVLink / NVSwitch overview —
  <https://www.nvidia.com/en-us/data-center/nvlink/>
- NVIDIA GB200 NVL72 — <https://www.nvidia.com/en-us/data-center/gb200-nvl72/>
- NVIDIA technical documentation — <https://docs.nvidia.com/>
- PCI-SIG specifications — <https://pcisig.com/specifications>
- OWASP ML Security Top 10 — <https://owasp.org/www-project-machine-learning-security-top-10/>
- MITRE ATLAS — <https://atlas.mitre.org/>
- NIST AI Risk Management Framework — <https://www.nist.gov/itl/ai-risk-management-framework>
