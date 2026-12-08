# exercise-03 — PCIe Gen5 / Gen6 Lane Budget — Solution

## 1. Solution overview

This is a quantitative design exercise. The learner is asked to size a PCIe
lane budget for a modern GPU node, show that each GPU gets an **x16 Gen5**
(or **x16 Gen6**, on the next generation) root-complex path to its NIC and to
system memory, and prove that the host CPU has enough lanes to meet that
budget without lane-starving storage, management, or boot devices.

The expected deliverable is:

1. A per-lane / per-slot bandwidth table (Gen5 and Gen6).
2. A per-GPU lane budget (GPU ↔ CPU, NIC ↔ CPU, storage ↔ CPU).
3. A system-level ledger showing total consumed lanes vs. available
   CPU lanes.
4. A short rationale on when PCIe is the bottleneck vs. when NVLink
   is.

## 2. Implementation — worked answer

### 2.1 PCIe per-lane and per-slot bandwidth table

| Gen | Encoded line rate | Encoding | Raw per-lane BW (1 direction) | Usable per-lane BW (1 direction, post-encoding overhead) | x8 (1 direction) | x16 (1 direction) |
|---|---|---|---|---|---|---|
| Gen3 | 8.0 GT/s | 128b/130b | 1.0 GB/s | ~0.98 GB/s | ~7.88 GB/s | ~15.75 GB/s |
| Gen4 | 16.0 GT/s | 128b/130b | 2.0 GB/s | ~1.97 GB/s | ~15.75 GB/s | ~31.5 GB/s |
| Gen5 | 32.0 GT/s | 128b/130b | 4.0 GB/s | ~3.94 GB/s | ~31.5 GB/s | ~63.0 GB/s |
| Gen6 | 64.0 GT/s | PAM4 + FLIT (242B FLIT, FEC) | 8.0 GB/s | ~7.56 GB/s* | ~60.5 GB/s* | ~121 GB/s* |

Notes:

- Numbers are **per direction**. PCIe is full-duplex, so bidirectional
  aggregate is 2× these figures.
- Gen5 keeps 128b/130b encoding (≈1.54% line overhead); Gen6 moves to
  PAM4 signalling at 32 GBd with FEC and FLIT framing, so encoding
  overhead is larger in absolute terms but the line rate doubles.
- *Gen6 usable throughput depends on FLIT sizing and FEC overhead. The
  ~7.56 GB/s/lane figure follows from the PCI-SIG PCIe 6.0 announcement
  that the specification "approximately doubles effective throughput over
  Gen5" with 256B FLIT framing and FEC; when citing a specific efficiency
  number in a design review, verify against the current PCIe 6.0 base
  specification section on FLIT framing
  (<https://pcisig.com/pci-express-6.0-specification>) rather than
  relying on secondary summaries.

Source: PCI-SIG specifications overview
(<https://pcisig.com/specifications>) and the PCI-SIG PCIe 6.0 product
announcement.

### 2.2 Per-GPU lane budget (reference, Gen5 generation)

A typical Gen5 AI compute node (HGX H100 8-way; or dense PCIe GPU boxes
like 8× H100 PCIe or 8× H200 PCIe) looks like this per GPU:

| Device | Lanes to root complex | Gen | Why |
|---|---|---|---|
| GPU ↔ CPU (host path, HBM-to-system memory, control, launch, D2H/H2D) | x16 Gen5 | 5 | Required for pinned-host staging and GPUDirect Storage; NVLink does *not* carry host traffic |
| NIC (per GPU, rail-aligned) | x16 Gen5 | 5 | A 400 GbE / NDR400 IB NIC is x16 Gen5; a 200 GbE / HDR NIC is x16 Gen4 |
| Boot / OS NVMe | x4 Gen4 or Gen5 | 4/5 | Not rate-limiting; placed on a PCH or dedicated root port |
| Dedicated local NVMe (if used) | x4 Gen5 | 5 | For checkpoint staging or hot-tier scratch |
| BMC / management | ×1 (PCH) | — | Not counted against GPU budget |

Per GPU lane footprint (ignoring boot / BMC): **x16 Gen5 for GPU +
x16 Gen5 for NIC = 32 Gen5 lanes per GPU, rail-aligned.**

### 2.3 System-level lane ledger (example: 8-GPU Gen5 node)

Assume dual-socket host with modern server CPUs that each expose ~80 PCIe
Gen5 lanes to peripherals, i.e. ~160 lanes per node before any
retimers / switches. Exact lane counts differ by CPU generation
(Intel Xeon 5th/6th Gen, AMD EPYC Genoa / Turin) and SKU — in a real
design review, quote the deployed SKU from Intel ark or the AMD EPYC
product brief rather than this reference figure.

| Consumer | Lanes | Gen |
|---|---|---|
| 8 × GPU host path | 128 | Gen5 |
| 8 × NIC (1 NIC per GPU, rail-aligned) | 128 | Gen5 |
| 2 × OS NVMe (mirrored boot) | 8 | Gen5 |
| 4 × local NVMe (scratch/checkpoint) | 16 | Gen5 |
| BMC / misc | — | — |
| **Total Gen5 lanes consumed** | **≈ 280** | Gen5 |

This exceeds ~160 directly from the CPU, which is why real HGX boards
use **PCIe switches / retimers** (Broadcom PEX / Astera Labs retimers)
between the CPU root complex and the GPU/NIC fan-out. The learner is
expected to note this — the sum "280 lanes" does not mean "280 lanes
direct from CPU"; the switch/retimer layer fans out from fewer uplink
lanes and provides lane-pair re-timing for signal integrity. The
tradeoff: PCIe switches add latency (hundreds of ns) and cost, but
they are required at Gen5+ for any non-trivial fan-out.

For a Gen6 node, the same logical budget halves in lane count for the
same bandwidth target — an x8 Gen6 link is roughly an x16 Gen5 link in
usable throughput. In practice, early Gen6 deployments are expected to
keep x16 slots (with retimers) rather than halve lane counts, because
the real pressure is not GPU-CPU bandwidth but the NIC side (400G → 800G).

### 2.4 When is PCIe the bottleneck?

PCIe is **not** the bottleneck for peer-to-peer GPU-to-GPU traffic
inside an HGX / NVL72 chassis; NVLink is. PCIe *is* the bottleneck for:

- **Host-to-device (H2D) and D2H**: dataloader staging, checkpoint
  I/O, host pinned buffers. On a Gen5 x16 path this caps at ~63 GB/s
  per direction, which is ~15× less than NVLink 5 bidirectional.
- **GPUDirect Storage** to a PCIe-attached filesystem or to a
  parallel FS over a NIC: bounded by the GPU↔NIC PCIe path, not by
  NVLink.
- **GPUDirect RDMA** to the network: bounded by the GPU↔NIC PCIe
  path. This is the key number for cross-node collectives: a NIC at
  x16 Gen5 → ~63 GB/s one-way per NIC, which matches a 400 Gb/s
  (50 GB/s) NIC with some headroom. A 400G NIC is "sized to Gen5";
  an 800G NIC pushes you toward Gen6 or dual-NIC-per-GPU.
- **CPU-side preprocessing**: anything that touches system memory
  through the GPU is PCIe-bound.

For a design question, the correct instinct is:

- Intra-node, same chassis, GPU peers: **NVLink**, not PCIe.
- Intra-node, GPU ↔ host memory or NIC: **PCIe**, size for x16 at
  the current generation.
- Cross-node: **NIC-bound**, and the PCIe path has to match the NIC
  rate end-to-end.

## 3. Validation steps

1. On a running Gen5 GPU node, run `lspci -vv` on each GPU and each NIC
   and confirm `LnkSta` shows `Speed 32GT/s, Width x16`. Downshifted
   links (`Speed 16GT/s`, `Width x8`) are a hardware or firmware fault
   and must be fixed.
2. On the same node, run `nvidia-smi -q -d PCI` and confirm reported
   PCIe generation and width match the LnkSta output.
3. Run `nvbandwidth --test host_to_device_memcpy` and
   `--test device_to_host_memcpy`. Expect ~55–60 GB/s on an x16 Gen5
   path; anything materially below this is a routing or DMAR / IOMMU
   issue, not a theoretical bandwidth issue.
4. Sum lanes consumed and compare against the CPU SKU's published PCIe
   lane count (Intel ark or AMD EPYC product briefs). If the sum
   exceeds direct CPU lanes, the design must include PCIe switches /
   retimers, and that must be reflected in the BOM.
5. Verify rail alignment: GPU_N and NIC_N must sit behind the same
   root port / switch fan-out so that GPUDirect RDMA does not cross
   CPU sockets. Cross-socket PCIe is a real, measurable penalty.

## 4. Rubric / review checklist

| # | Criterion | Weight |
|---|---|---|
| R1 | Correct per-lane and per-slot BW table for Gen3, Gen4, Gen5, and (nominally) Gen6, with encoding noted | 20% |
| R2 | Per-GPU lane budget including both GPU host path and rail-aligned NIC | 15% |
| R3 | System-level lane ledger that notices total consumed lanes exceed direct CPU lanes, and introduces PCIe switch/retimer | 20% |
| R4 | Correctly identifies where PCIe is bottleneck (H2D/D2H, GPUDirect Storage, GPUDirect RDMA) and where it is not (intra-NVLink peer traffic) | 15% |
| R5 | Validation steps use real commands (`lspci -vv`, `nvidia-smi -q -d PCI`, `nvbandwidth`) | 15% |
| R6 | Notes rail alignment and cross-socket penalty | 10% |
| R7 | Cites PCI-SIG for spec, not secondary sources | 5% |

Pass threshold: 75%.

## 5. Common mistakes

- **Dropping the encoding term.** Gen5 is 32 GT/s per lane, not 32
  Gb/s per lane; the 128b/130b encoding gives ~3.94 GB/s/lane usable,
  not 4.0 GB/s/lane.
- **Treating PCIe as half-duplex.** PCIe is full-duplex per lane; any
  budget that conflates send+receive with one direction is off by 2.
- **Ignoring the PCIe switch layer.** On any 8-GPU node you cannot
  wire 280 Gen5 lanes directly to the CPU; the design *must* include
  retimers or switches, and this must be in the BOM.
- **Thinking NVLink replaces PCIe for host traffic.** NVLink is
  GPU-to-GPU (and GB200 C2C is Grace-to-Blackwell); the x86 CPU still
  reaches GPUs via PCIe, so the host-side bandwidth to every GPU is
  always PCIe-bound.
- **Assuming Gen6 just halves lane counts.** In early Gen6 deployments
  the pressure is 800G NIC side; slots are still x16.
- **Ignoring cross-socket PCIe.** A NIC on socket-1 serving a GPU on
  socket-0 traverses the CPU interconnect (UPI / Infinity Fabric);
  this is a real, measurable throughput and latency penalty and
  routinely turns up as a mystery slow-trainer.

## 6. References

- PCI-SIG specifications — <https://pcisig.com/specifications>
- PCI-SIG PCIe 6.0 technology overview —
  <https://pcisig.com/pci-express-6.0-specification>
- NVIDIA `nvbandwidth` tool —
  <https://github.com/NVIDIA/nvbandwidth> (official NVIDIA tool)
- NVIDIA GPUDirect RDMA documentation —
  <https://docs.nvidia.com/cuda/gpudirect-rdma/>
- Intel Xeon PCIe lane documentation — <https://www.intel.com/content/www/us/en/products/docs/processors/xeon/>
- AMD EPYC PCIe documentation —
  <https://www.amd.com/en/products/processors/server/epyc.html>
- OWASP ML Security Top 10 — <https://owasp.org/www-project-machine-learning-security-top-10/>
- MITRE ATLAS — <https://atlas.mitre.org/>
- NIST AI Risk Management Framework — <https://www.nist.gov/itl/ai-risk-management-framework>
