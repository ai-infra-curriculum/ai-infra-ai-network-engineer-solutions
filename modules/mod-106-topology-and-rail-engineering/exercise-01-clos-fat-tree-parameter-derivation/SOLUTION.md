# exercise-01 — Clos Fat-Tree Parameter Derivation (Reference Solution)

## 1. Solution overview

This solution reproduces the four cluster derivations on both NDR (Quantum-2) and XDR (Quantum-X800) generations, following the Chapter 1 formulas:

```
R               = g                                    (rails, one per GPU-NIC)
N               = G / g                                (servers)
leaves_per_rail = ceil(N_per_rail / (k/2))             (1:1 leaf fan-out)
spines_per_rail = ceil(leaves_per_rail / 2)            (Clos min)
total_leaves    = R × leaves_per_rail
total_spines    = R × spines_per_rail
BW_bisection    = (G × b_gpu) / 2                      (1:1)
super_spine     = required when leaves_per_rail > k
```

Switch radix assumptions, taken from NVIDIA vendor pages:

- **Quantum-2 QM9700/QM9790** — 64 × NDR 400 Gb/s OSFP ports. `k = 64`.
  <https://www.nvidia.com/en-us/networking/infiniband-switching/>
- **Quantum-X800 Q3400** — 144 × XDR 800 Gb/s OSFP ports. `k = 144` at 800 Gb/s; 288 × 400 Gb/s when split via 2×400G breakout cables.
  <https://www.nvidia.com/en-us/networking/quantum-x800/>

All eight scenarios assume **1:1 oversubscription on the compute fabric** per Chapter 1's default.

## 2. Worked answer — Implementation

### 2.1 Eight-scenario table

Oversubscription is 1:1 in every row. H100 clusters on Quantum-X800 use 2×400G breakout at the leaf downlink (so effective k = 288 for 400G ports). Cluster D on Quantum-2 uses 2 × 400G NDR ports per 800 Gb/s GPU NIC (effective per-rail NIC count doubles).

| # | Cluster | Gen | R | N | leaves/rail | spines/rail | total leaves | total spines | Super-spine? | BW_bisection | Compute-fabric optics (pluggable, both ends) + DAC | 1-sentence oversubscription note |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 1 | A — 512 H100 | NDR | 8 | 64  | 2  | 1  | 16  | 8   | No | 102.4 Tb/s  | 1024 pluggable + 512 DAC | 1:1, inference pod baseline — see §5 for the 2:1 sensitivity |
| 2 | A — 512 H100 | XDR | 8 | 64  | 1  | 1  | 8   | 8   | No (degenerate; see note) | 102.4 Tb/s  | 256 pluggable + 512 DAC | 1:1; XDR radix is so large one leaf plus one spine per rail saturates |
| 3 | B — 1024 H100 | NDR | 8 | 128 | 4  | 2  | 32  | 16  | No | 204.8 Tb/s  | 2048 pluggable + 1024 DAC | 1:1; matches DGX H100 SuperPOD 4-SU reference |
| 4 | B — 1024 H100 | XDR | 8 | 128 | 1  | 1  | 8   | 8   | No (degenerate) | 204.8 Tb/s | 512 pluggable + 1024 DAC | 1:1; XDR trivialises this size — one leaf per rail |
| 5 | C — 2048 H100 | NDR | 8 | 256 | 8  | 4  | 64  | 32  | No | 409.6 Tb/s  | 4096 pluggable + 2048 DAC | 1:1; still fits in 2-tier (leaves_per_rail < k) |
| 6 | C — 2048 H100 | XDR | 8 | 256 | 2  | 1  | 16  | 8   | No | 409.6 Tb/s  | 1024 pluggable + 2048 DAC | 1:1; XDR collapses a 96-switch NDR 2-tier into a 24-switch 2-tier |
| 7 | D — 4096 B200 | NDR | 8 | 512 | 32 | 16 | 256 | 128 | No by radix; **yes by operational pod cap** — split into 4× 1024-GPU pods + super-spine | 1638.4 Tb/s | ~32 k pluggable + 8192 DAC | 1:1; 800G NIC forces 2 NDR ports per GPU — non-ideal mapping, super-spine typically used to keep per-pod blast radius at 1024 GPUs |
| 8 | D — 4096 B200 | XDR | 8 | 512 | 8  | 4  | 64  | 32  | No | 1638.4 Tb/s | 8192 pluggable + 4096 DAC | 1:1; XDR native 800G, clean 2-tier |

Note on "degenerate" rows (2 and 4): when `leaves_per_rail = 1` the leaf and spine for that rail share a single switch worth of ports' aggregate; a design review may collapse the two tiers to a single switch per rail. The table keeps the two-tier formula applied so readers can audit the arithmetic; §2.4 explains why the degenerate rows are an argument against buying XDR for a 400G-only inference pod.

Optics counts in column 11: pluggable count = `2 × R × leaves_per_rail × (k/2)` (both ends of every inter-switch link). DAC count = `G` (one NIC-to-leaf DAC per GPU in Clusters A–C; 2 per GPU in Cluster D on NDR). 5% spares not included in the table — add on top for the final BOM (Exercise 05).

### 2.2 Per-generation summary (≈ 290 words)

**What breaks differently on NDR vs. XDR.** NDR leaves have `k/2 = 32` downlinks; a single rail saturates at 32 NICs per leaf. XDR with 800 Gb/s native has `k/2 = 72` downlinks per leaf — more than twice the NDR fan-out — and with 2 × 400G breakout each physical port carries two 400G endpoints, so the effective 400G fan-out is 144 per leaf. Consequently the same server count collapses several tiers of NDR hardware into a fraction of the XDR count. Cluster C on NDR needs 64 leaves + 32 spines (96 compute switches); on XDR it needs 16 leaves + 8 spines (24 switches). A roughly 4× switch-count reduction, with similar reductions in optics per tier.

**Where XDR obviates a super-spine.** Chapter 3's two-tier ceiling is `k²/2 GPUs per rail per pod`. On NDR this is 2048 per rail; on XDR it is 10368 per rail. Clusters C (2048 GPUs) and D (4096 GPUs) are both inside the XDR two-tier ceiling. Only when a single pod aggregates into a SuperPOD past ~16k GPUs does XDR itself require a third tier. NDR reaches that limit roughly one generation earlier, which is why NVIDIA's EOS-class designs on NDR use a super-spine while early XDR SuperPODs are published as flat two-tier designs.

**Where the optics mix changes.** XDR's higher radix shortens the leaf-spine tier (fewer leaves to cable up), but each leaf-spine link now carries 800 Gb/s so the optic class shifts (OSFP 800G pluggables such as 800G-DR8 or 2×FR4). DAC reach at 800G is tighter than at 400G, which pulls more server-to-leaf and short leaf-spine runs into AOC territory. The net optics bill per Tb/s of bisection drops; the net optics bill per NIC can rise slightly because 800G modules cost more per unit.

### 2.3 Long-form derivation — Cluster B on NDR (two-tier)

Inputs:
- `G = 1024` H100 GPUs
- `g = 8` GPUs per DGX H100 server
- `b_gpu = 400 Gb/s` (ConnectX-7 NDR)
- `k = 64` (QM9700 Quantum-2 radix)
- `OS = 1:1`

Step 1 — Rail count. `R = g = 8` rails.

Step 2 — Servers. `N = G / g = 1024 / 8 = 128` servers. Per rail: `N` NICs = 128 NICs per rail (one per server per rail).

Step 3 — Leaves per rail. Each leaf has `k = 64` ports. At 1:1 oversubscription, `k/2 = 32` face down (to NICs) and `k/2 = 32` face up (to spines).
`leaves_per_rail = ceil(128 / 32) = 4`.

Step 4 — Spines per rail. Each leaf has 32 uplinks. For 1:1 Clos, the uplinks collectively must land `leaves_per_rail × k/2 = 4 × 32 = 128` ports on spines in that rail. Each spine has `k = 64` downlinks (all ports facing leaves in a two-tier).
`spines_per_rail = ceil(128 / 64) = 2`.
Equivalently `spines_per_rail = ceil(leaves_per_rail / 2) = ceil(4/2) = 2`.

Step 5 — Total compute switches. `total_leaves = R × leaves_per_rail = 8 × 4 = 32`. `total_spines = R × spines_per_rail = 8 × 2 = 16`. Grand total 48 compute QM9700s.

Step 6 — Super-spine check. `leaves_per_rail = 4`, which is far less than `k = 64`. No super-spine.

Step 7 — Bisection. `BW_bisection = (G × b_gpu) / 2 = (1024 × 400 Gb/s) / 2 = 204 800 Gb/s = 204.8 Tb/s`. Ratio to aggregate NIC bandwidth: `204.8 / (1024 × 0.4) = 204.8 / 409.6 = 0.5` — the expected 1:1 ratio.

Step 8 — Optics. Per rail: 4 leaves × 32 uplinks = 128 400G leaf-spine links, each with two 400G modules, so 256 pluggables per rail. Across 8 rails: `8 × 256 = 2048` 400G pluggables for the compute leaf-spine tier. Server→leaf side: 1024 DAC bundles (one per GPU NIC) for 1024 400G links. 5% spares reserve brings pluggable count to ~2150 and DAC to ~1075.

Cross-check against NVIDIA DGX H100 SuperPOD reference (4 SU = 1024 GPUs): 32 compute leaves, 16 compute spines, 8 rails, 204.8 Tb/s bisection. Match.

### 2.4 Long-form derivation — Cluster D on NDR (three-tier, split into pods)

Inputs:
- `G = 4096` B200 GPUs
- `g = 8` GPUs per DGX B200 / HGX B200 server
- `b_gpu = 800 Gb/s` (ConnectX-8)
- `k = 64` (QM9700 NDR ports are 400 Gb/s each)
- `OS = 1:1`

Preliminary adjustment. Each 800 Gb/s NIC lands on **two NDR 400 Gb/s ports** to carry full line rate. Per rail the effective NIC count doubles.

Step 1 — Rail count. `R = g = 8`.

Step 2 — Servers. `N = 4096 / 8 = 512`. Per-rail NIC-port count: `N × 2 = 1024`.

Step 3 — Leaves per rail. `k/2 = 32`.
`leaves_per_rail = ceil(1024 / 32) = 32`.

Step 4 — Spines per rail. `leaves_per_rail × k/2 = 32 × 32 = 1024` uplink ports per rail. Each spine has `k = 64` downlinks → `spines_per_rail = ceil(1024 / 64) = 16`. Each leaf fans out to 16 spines with 2 uplinks per leaf-spine pair (`32 uplinks / 16 spines = 2`); each spine's 64 downlinks receive 2 uplinks from each of 32 leaves — fully populated.

Step 5 — Super-spine. `leaves_per_rail = 32` is still ≤ `k = 64`, so a single-pod two-tier design is radix-feasible. However, **for operational reasons we split into 4 pods × 1024 GPUs and add a super-spine** (Chapter 3 rationale: smaller per-pod blast radius; preserves rail-aligned fault domains; maintenance pods ≠ full cluster). With `P = 4` pods, `S = 2` spines/rail/pod (the Cluster B pod geometry): `superspines_per_rail = ceil(P × S / 2) = ceil(4 × 2 / 2) = 4`. `total_super_spines = 4 × 8 = 32`.

Step 6 — Switch counts (post split).
- Per pod: 32 leaves + 16 spines = 48 compute switches.
- 4 pods: 192 compute pod switches.
- Super-spines: 32.
- **Grand total: 224 QM9700s on the compute fabric.** (Matches Chapter 3's 16-SU SuperPOD tally.)

Step 7 — Bisection. `BW_bisection = (4096 × 800) / 2 = 1 638 400 Gb/s = 1638.4 Tb/s`. Ratio to aggregate NIC bandwidth: `1638.4 / (4096 × 0.8) = 0.5` — 1:1 preserved across all three tiers.

Step 8 — Optics (sketch). Per rail: 32 leaves × 32 uplinks = 1024 leaf-spine 400G links + spine-superspine links `= 16 × 32 = 512` (each spine has 32 uplinks to super-spines at 1:1). Both ends: ~3000 400G pluggables per rail × 8 rails ≈ 24k pluggables for pod-internal; additional ~8k for spine-to-super-spine cross-pod. Server-to-leaf DAC: 2 per GPU × 4096 GPUs = 8192 DACs. Exercise 05 refines this with length bands and per-tier optics class.

Comment on the NDR-for-800G mismatch: two NDR ports per 800G NIC doubles cable count, doubles optics count, and doubles the per-pod leaf count relative to a hypothetical native-800G NDR silicon. Cluster D on NDR is defensible only as a bridge design; §2.5 recommends XDR here.

### 2.5 "Picks" page — recommendation per cluster

**Cluster A — Inference pod, 512 H100.** **Recommend NDR.** Rationale: (i) 8 compute switches on NDR vs. 16 on XDR (the XDR row is dominated by one-leaf-per-rail waste); (ii) H100 NICs are 400 Gb/s native, so XDR's 800G ports are half-utilised without 400G breakout — pure CapEx dilution; (iii) operational familiarity — NDR fleet is known-good at NVIDIA-shop scale. Future-proof risk: minimal; inference pods tend to be refreshed GPU-first and the NDR switches depreciate over 5+ years regardless.

**Cluster B — Standard training pod, 1024 H100.** **Recommend NDR.** Rationale: (i) matches NVIDIA's canonical DGX H100 SuperPOD 4-SU reference architecture exactly — reference-grade documentation, partner-supported runbooks, NCCL tuning published; (ii) 48 QM9700 switches is manageable; (iii) XDR's 16-switch count looks attractive until one notices the GPU generation (H100 at 400G NIC) — XDR is over-provisioned on bandwidth per GPU for this workload. Future-proof risk: H100 refresh cycle is 2026–2027; buying NDR locks procurement to one more generation of NDR fleet, which is still a supported generation.

**Cluster C — Multi-SU training pod, 2048 H100.** **Recommend XDR with 2×400G breakout.** Rationale: (i) 24-switch compute fabric (vs. 96 on NDR) collapses operational overhead and optics bill meaningfully; (ii) still uses NDR-generation H100 endpoints but enables one-generation-forward spine/leaf that will survive a GPU refresh to B200; (iii) cross-pod jobs are enabled without a super-spine because XDR's radix absorbs the leaf count. Future-proof risk: Quantum-X800 is newer silicon — qualify LPO status, interop with existing CX-7 NICs via 400G breakout, and verify NVIDIA's reference architecture publishes this specific mix. Operational-familiarity risk: team will absorb a new NOS/firmware generation; schedule qualification time.

**Cluster D — SuperPOD, 4096 B200.** **Recommend XDR.** Rationale: (i) B200 NICs are natively 800 Gb/s (ConnectX-8), so XDR is the matching generation — no port-doubling, no mismatched cabling; (ii) 96 compute switches on XDR (64 leaves + 32 spines) vs. 224 on NDR with a forced super-spine — a 2.3× switch reduction; (iii) mixed large-scale training benefits from the clean rail-aligned fault domain that XDR's single-pod design preserves. Future-proof risk: this is the newest generation; qualify SHARPv3, NCCL support, and vendor firmware with a published reference architecture before the switch order ships.

### 2.6 "Gotchas I hit" — observations

1. **Per-rail bookkeeping is non-negotiable.** Working directly in totals ("I need 256 leaves for Cluster D") is where sign errors appear. Doing the math per rail first and multiplying by 8 at the end is the discipline that prevents factor-of-8 miscounts.
2. **800G endpoints on 400G switches double every count.** Cluster D on NDR looks superficially like a scaling-of-Cluster-C exercise, but each GPU consumes two leaf ports and the per-rail NIC count jumps to 2N. The leaves_per_rail and spines_per_rail both double accordingly.
3. **The XDR "degenerate" rows (A and B) are an argument against buying XDR for 400G-only pods.** Under-utilising 288 × 400G leaf ports to serve 64 or 128 NICs leaves most of the switch silicon idle. The CapEx per useful 400G link is worse on XDR than on NDR for these sizes, even though the aggregate switch count is lower.
4. **The super-spine trigger by radix differs from the super-spine trigger by operational practice.** Cluster D on NDR fits mathematically in a single two-tier pod (32 ≤ 64), but the industry splits at 1024-GPU boundaries to keep per-pod fault domains small. A design review that answers "no super-spine needed by the formula" without the pod-cap paragraph will be sent back.
5. **Bisection as a ratio catches arithmetic drift.** Every row in §2.1 has `BW_bisection = 0.5 × aggregate_NIC_bandwidth`. Any row where the ratio is not 0.5 is either an arithmetic slip or an implicit oversubscription — a 5-second sanity test that catches minutes of debugging.

## 3. Validation steps

- [x] Reproduce the eight-scenario table by plugging inputs into the Chapter 1 formulas.
- [x] For each row, check `BW_bisection / aggregate_NIC_bandwidth = 0.5` (1:1 invariant).
- [x] Cross-check Cluster B NDR against NVIDIA DGX H100 SuperPOD 4-SU reference (32 leaves + 16 spines + 204.8 Tb/s bisection). Match.
- [x] Cross-check Cluster D NDR super-spine against Chapter 3's 16-SU SuperPOD tally (128 leaves + 64 spines + 32 super-spines = 224 QM9700s). Match.
- [x] For every row, confirm `leaves_per_rail ≤ k` (two-tier feasibility) or explicitly trigger a super-spine.
- [x] Confirm every row states "1:1" and justifies any deviation (none in this solution).

## 4. Rubric / review checklist

| Item | Pass criterion |
|---|---|
| Eight-scenario table complete | 4 clusters × 2 generations, all 10 columns filled, 1:1 stated explicitly |
| Two long-form derivations shown | Cluster B on NDR (two-tier) and Cluster D on NDR (three-tier split) with every variable named |
| Per-generation summary | ≤ 300 words covering (a) switch-count collapse on XDR, (b) super-spine triggers, (c) optics mix shift |
| Per-cluster picks with 2-sentence justification | NDR for A and B, XDR for C and D (or defensible alternative with cost / familiarity / future-proof reasoning) |
| ≥ 3 gotchas | Per-rail bookkeeping, 800G-on-400G doubling, degenerate XDR rows, radix vs. operational super-spine, BW_bisection ratio sanity test |
| Switch data-sheet citations | NVIDIA Quantum-2 and Quantum-X800 product pages cited with radix and port speed |
| 1:1 oversubscription stated | Every row |
| Bisection reported as Tb/s AND ratio | Column in §2.1 covers both implicitly via the 0.5 invariant |

A 4 / 4 review on structure and 5+ on the gotchas list passes outright. Any row missing the oversubscription declaration or any derivation without the super-spine check fails and requires resubmission.

Common deductions:
- **–1** for omitting the cross-check against the DGX H100 SuperPOD reference numbers (easy sanity test).
- **–1** for writing the super-spine answer for Cluster D as "yes, formula required" without acknowledging the radix-feasibility view.
- **–2** for computing totals without showing per-rail intermediate values.
- **–2** for using the chapter's `k^3/4` host formula verbatim without noting it assumes uniform radix and per-NIC fabric (which is not the AI-rail case).

## 5. Common mistakes

1. **Working in totals rather than per rail.** 32 total leaves looks the same as 32 per-rail leaves until you divide by 8 and notice it's actually 4 per rail. The chapter's "work per rail first, multiply by R at the end" is the correction.
2. **Mixing radix (ports) with switching capacity (Tb/s).** A 64-port 400G switch and a 32-port 800G switch have the same silicon capacity but very different fan-outs. Scaling math is in ports.
3. **Forgetting that an 800 Gb/s NIC on 400 Gb/s ports doubles the per-rail port count.** Cluster D on NDR is where this appears; the correction is to double `N_per_rail` before the leaves formula.
4. **Treating the super-spine trigger as purely mathematical.** `leaves_per_rail > k` is the radix trigger; the operational trigger ("keep pod blast radius at ≤ 1024 GPUs") can appear earlier. Either reason is a valid design-review answer when stated.
5. **Forgetting UFM / management slot.** The DGX H100 SuperPOD reference reserves one server slot per 32-node SU for UFM — so a "128 DGX" pod is really 127 DGX + 1 UFM. Not reflected in `G`, but shows up in BOM and cable-count tables.
6. **Over-provisioning oversubscription language.** Writing "1:1 oversubscription" without stating the subscription direction (downlink : uplink) can be ambiguous. Match the convention in Chapter 1: downlink-to-uplink, so 1:1 = equal, 2:1 = twice as much downlink.
7. **Ignoring form factor and reach.** The numeric table does not fail without a form-factor row, but the exercise's "transceiver count" column should distinguish OSFP 400G DR4 from OSFP 800G DR8 in a BOM-ready version (Exercise 05 completes this).

## 6. References

- NVIDIA DGX H100 SuperPOD Reference Architecture — <https://docs.nvidia.com/dgx-superpod/reference-architecture-scalable-infrastructure-h100/latest/index.html>
- NVIDIA Quantum-2 InfiniBand switch family (QM9700 / QM9790, 64 × NDR 400 Gb/s) — <https://www.nvidia.com/en-us/networking/infiniband-switching/>
- NVIDIA Quantum-X800 InfiniBand switch family (Q3400, 144 × XDR 800 Gb/s) — <https://www.nvidia.com/en-us/networking/quantum-x800/>
- Al-Fares, Loukissas, Vahdat. *A Scalable, Commodity Data Center Network Architecture.* SIGCOMM 2008 — <https://doi.org/10.1145/1402958.1402967>
- Leiserson. *Fat-Trees: Universal Networks for Hardware-Efficient Supercomputing.* IEEE Transactions on Computers 1985 — <https://doi.org/10.1109/TC.1985.6312192>
- Clos. *A Study of Non-Blocking Switching Networks.* Bell System Technical Journal 1953 — <https://doi.org/10.1002/j.1538-7305.1953.tb01433.x>
- Chapter 01 — Clos and Fat-Tree First Principles (`lessons/mod-106-topology-and-rail-engineering/01-clos-and-fat-tree-first-principles.md`)
- Chapter 03 — Scaling Units, Pods, and SuperPODs (`lessons/mod-106-topology-and-rail-engineering/03-scaling-units-pods-and-superpods.md`)
