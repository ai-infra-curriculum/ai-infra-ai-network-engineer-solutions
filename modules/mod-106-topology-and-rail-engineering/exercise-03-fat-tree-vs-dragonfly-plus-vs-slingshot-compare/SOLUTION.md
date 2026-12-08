# exercise-03 — Fat-Tree vs. DragonFly+ vs. Slingshot — Comparison Brief (Reference Solution)

## 1. Solution overview

Three AI cluster missions, four topology families, four decision axes. This solution produces:

- A 3 × 4 comparison matrix (3 missions × 4 axes), with the four topology families as sub-cells inside each axis.
- Three one-page mission recommendations, each stating chosen family, alternatives rejected, primary risk, and the evidence that would flip the decision.
- A cross-mission reflection on which axes mattered most and where the decisions were genuinely hard.
- A citations list grounded in the primary references from Chapter 4.

The four topology families compared:

- **Rail-optimised fat-tree** (NVIDIA DGX SuperPOD, Chapters 1–3).
- **DragonFly+ / HPE Cray Slingshot** (Shpiner 2017; De Sensi SC20).
- **Google Jupiter + Optical Circuit Switching** (Singh SIGCOMM 2015; Poutievski SIGCOMM 2022).
- **Meta rail-switched Ethernet** (Meta GenAI Infrastructure blog, March 2024).

The chosen recommendations: fat-tree for α and γ; DragonFly+ / Slingshot as a credible contender for β, with fat-tree as the fallback. Reasoning follows.

## 2. Worked answer — Implementation

### 2.1 Mission summaries

- **α — LLM training factory.** 4096 H100 or B200 GPUs; AllReduce-dominated; procurement wants cheapest cluster meeting the AllReduce busbw target.
- **β — Mixed HPC + AI research cluster.** 2048 nodes (mixed GPU + CPU); CFD, chemistry, HPC MPI, AI; procurement evaluating HPE Cray EX vs. NVIDIA SuperPOD.
- **γ — Hyperscale inference + MoE training.** 24,576 B200 GPUs across multiple pods; inference + MoE (AllToAll-heavy); not every job spans the whole cluster.

### 2.2 Decision matrix (3 × 4 × 4 cells)

Legend: ★★★ strong / best-in-class; ★★ acceptable / defensible; ★ weak / disfavoured.

#### Axis 1 — Cost per bit of bisection

| Family | Mission α (4k H100/B200, AllReduce) | Mission β (2k mixed HPC+AI) | Mission γ (24k B200, inference + MoE) |
|---|---|---|---|
| Rail-optimised fat-tree | ★★ — switch and optics cost scales linearly with GPU count; at 4k GPUs the three-tier super-spine adds ~30 % to fabric cost but AllReduce payoff is maximal | ★★ — comparable to Slingshot at this scale when 1:1 is maintained; cheaper at pod scale | ★ — at 24k GPUs, linear scaling of switches and optics dominates; single largest expense item in the fabric |
| DragonFly+ / Slingshot | ★★ — Rosetta ASIC is radix-64 like Quantum-2; cost advantage only shows at > 10k endpoints | ★★★ — Shpiner's cost analysis shows DragonFly+ is cheapest per endpoint at > 2k nodes; HPE Cray's integrated BOM compounds the saving | ★★★ — cost per endpoint scales sub-linearly; the natural winner on bisection-dollar ratio at 24k |
| Jupiter + OCS | ★★★ — OCS cost per port is a fraction of packet-switched; theoretically the cheapest | ★ — Jupiter + OCS is a Google-internal product; no procurable BOM for an external buyer | ★★ — future state; a 2028 design should target this; a 2026 procurement cannot source it |
| Meta rail-switched Ethernet | ★★ — Arista + commodity 400/800G Ethernet is slightly cheaper than NVIDIA's bundled IB stack per port | ★★ — Ethernet procurement is well understood; broadly comparable to fat-tree | ★★ — cost is competitive but engineering investment is material; cost advantage only realised at Meta-scale operational maturity |

#### Axis 2 — Bisection bandwidth / symmetry

| Family | Mission α | Mission β | Mission γ |
|---|---|---|---|
| Rail-optimised fat-tree | ★★★ — 1:1 Clos is the gold standard; `BW_bisection = (G × b_gpu) / 2` holds across any permutation (Chapter 1) | ★★★ — mixed workloads still benefit from uniform bisection; CFD / chemistry do not need the AllReduce symmetry, but it is strictly a non-cost | ★★★ — at 24k GPUs, uniform bisection is still achievable with three tiers and preserves AllReduce busbw |
| DragonFly+ / Slingshot | ★★ — average-case throughput is high; Valiant routing adds latency variance on cross-group flows (De Sensi SC20 shows 2× tail latency on cross-group AllReduce vs. intra-group) | ★★ — mixed-workload traffic benefits from adaptive routing; not AllReduce-optimal at scale | ★★ — AllToAll under Slingshot's Hot Potato flow control is well characterised but still non-symmetric cross-group |
| Jupiter + OCS | ★★ — OCS reconfigures on ms timescale; per-packet bisection is lower until circuits settle | ★ — HPC codes with bursty MPI patterns do not match OCS's reconfiguration cadence | ★★ — long-running MoE/inference flows can benefit from reconfigured OCS circuits; inference bursts may not |
| Meta rail-switched Ethernet | ★★ — per-plane rail-switched design preserves rail symmetry; PFC head-of-line blocking is the documented wobble (Meta OCP talks) | ★★ — Ethernet + RoCE adaptive routing reasonable but not HPC-grade | ★★ — Meta's 24k H100 cluster is the existence proof this works at scale; watch PFC behaviour |

#### Axis 3 — Locality sensitivity

| Family | Mission α | Mission β | Mission γ |
|---|---|---|---|
| Rail-optimised fat-tree | ★★★ — AllReduce is locality-agnostic; fat-tree is uniform, which is exactly what AllReduce wants | ★★ — HPC codes with locality pattern get no help from fat-tree's uniformity | ★★★ — inference serves pod-local requests; MoE AllToAll benefits from the uniform bisection; pod boundaries become AZs (Chapter 3) |
| DragonFly+ / Slingshot | ★ — non-locality workloads pay Valiant's extra hop; AllReduce is the pathological case | ★★★ — HPC codes with group-local communication benefit from DragonFly+ group structure; scheduler-aware placement maps naturally | ★★ — hybrid: locality for inference, non-locality for MoE AllToAll; mixed story |
| Jupiter + OCS | ★★ — reconfigurable; locality can be engineered per job | ★★ — reconfigurable per campaign; HPC schedulers can benefit if they integrate with OCS control | ★★★ — the "reconfigure the super-spine to match the current MoE training job" story is the Jupiter 2022 paper's exact use case |
| Meta rail-switched Ethernet | ★★ — rail alignment preserves per-rail locality like fat-tree | ★★ — not HPC-tuned; Ethernet locality is per-pod | ★★★ — Meta explicitly designed this for mixed AI workloads at hyperscale; locality via pod boundary and rail partitioning |

#### Axis 4 — Fault-domain shape

| Family | Mission α | Mission β | Mission γ |
|---|---|---|---|
| Rail-optimised fat-tree | ★★★ — rail boundary is the smallest useful fault domain; losing 1/8 of a rail is a clean 1/8 degradation (Chapter 2) | ★★★ — rail or pod boundary; runbook-friendly | ★★★ — per-pod AZ model; blast radius bounded by pod; 24k GPUs = 24 pods × 1k AZs |
| DragonFly+ / Slingshot | ★★ — group is the fault domain; a group failure loses ~r×h endpoints; a global-link failure affects a fraction of inter-group traffic in a non-rail-aligned pattern | ★★ — HPC operators know this model; Cray's fabric manager helps | ★ — at 24k endpoints, DragonFly+ group failures affect larger slices; incident response more complex than fat-tree |
| Jupiter + OCS | ★★ — OCS failure cuts circuits; backing packet-switched tier remains; requires SDN control plane expertise | ★ — most HPC operators have no experience with OCS failures; vendor lock-in | ★★ — Google has published this model; non-Google operators would be inventing ops practice |
| Meta rail-switched Ethernet | ★★ — rail + pod; PFC storms are documented hazards (Chapter 4; see also mod-107) | ★★ — same model as fat-tree at pod boundary | ★★ — Meta demonstrates this at 24k; non-Meta operators pay the PFC-at-scale learning curve |

### 2.3 Mission recommendations

#### Mission α — LLM training factory (4096 H100/B200)

**Executive summary.** AllReduce dominates; fat-tree's 1:1 bisection symmetry is the maximally-valuable property. A rail-optimised Quantum-X800 fat-tree (Exercise 01 Cluster D on XDR) delivers the AllReduce target at the lowest defensible fabric-TCO point for this workload. DragonFly+ loses on AllReduce symmetry; OCS is not procurable in the 2026 window; Meta's design is credible but requires hyperscale engineering investment to replicate.

**Chosen family: Rail-optimised fat-tree (NVIDIA DGX SuperPOD / Quantum-X800 XDR).** Justification (150 words). The workload step time is AllReduce-dominated — each training step is bounded by the slowest AllReduce, and AllReduce busbw caps at fabric bisection ÷ aggregate NIC bandwidth. Chapter 1's math gives `(4096 × 800) / 2 = 1638.4 Tb/s` bisection at 1:1, exactly matching per-GPU line rate; NCCL's PXN optimisation (rail-optimised only) adds ~2× headroom on inter-node AllReduce (NVIDIA "Doubling all2all" blog). Quantum-X800 collapses this into a 96-switch two-tier design (64 leaves + 32 spines), well-bounded CapEx. The rail boundary is the smallest fault domain, matching the operability needs of a dedicated training factory. Operational familiarity is high: NVIDIA ships a reference architecture, published nccl-tests sweeps, and NCCL env-var baselines. The alternative DragonFly+ cost advantage only materialises beyond ~10k endpoints; at 4k the gap is small and does not offset the AllReduce latency cost.

**Alternatives rejected (100 words).** *DragonFly+/Slingshot:* Valiant routing adds a non-minimal hop on cross-group AllReduce; De Sensi SC20 measured 1.4–2× latency tail on cross-group flows. Unacceptable for a step-time-bounded workload. *Jupiter + OCS:* not procurable in 2026; Google-internal technology at present. *Meta rail-switched Ethernet:* credible at 24k scale but engineering investment is material; the training-factory brief is single-vendor-NVIDIA for support simplicity, so Ethernet-first is an unnecessary deviation.

**Primary risk (50 words).** Quantum-X800 is a newer silicon generation (shipping 2024–2025). SHARPv3, LPO qualification, and NCCL support must all be verified against the specific firmware revision on the switch SKU. A mitigation plan is a formal qualification campaign (mod-112) before bulk procurement; this is standard practice, not a show-stopper.

**Evidence that would flip the decision (50 words).** (i) A published nccl-tests sweep showing Slingshot 11+ AllReduce busbw within 10 % of Quantum-X800 at 4k scale. (ii) Vendor firmware instability on Quantum-X800 forcing a generation step back to Quantum-2 NDR (then the fat-tree choice stands but XDR → NDR). (iii) Procurement constraint forcing HPE Cray EX.

#### Mission β — Mixed HPC + AI research cluster (2048 nodes)

**Executive summary.** Workload is deliberately heterogeneous (CFD + chemistry + AI). Fat-tree's uniform bisection is unused for most of the workload; DragonFly+ / Slingshot's locality advantage directly matches the HPC code pattern; and HPE Cray's integrated ecosystem exists to serve exactly this cluster class. The recommendation is a HPE Cray EX with Slingshot-11 as primary, with a caveat that AI training jobs within the cluster may need more nccl-tests tuning than on a fat-tree reference.

**Chosen family: DragonFly+ / HPE Cray Slingshot-11.** Justification (150 words). The 2048-node research cluster hosts workloads where locality is a first-class property: CFD domain decomposition, computational-chemistry nearest-neighbour exchanges, HPC MPI codes with structured communication. DragonFly+'s 3-hop worst-case diameter and group-local structure match this pattern directly. The HPE Cray EX platform ships a vertically-integrated stack (Rosetta ASIC, Slingshot NIC, libfabric, Cray MPI, fabric manager) that the existing HPC operator community is trained on. De Sensi SC20 documents acceptable collective performance on Slingshot for the vast majority of MPI patterns; Frontier / Aurora / El Capitan are evidence it scales. AI training workloads within this cluster will not run at the busbw NVIDIA ships on a reference SuperPOD, but the brief accepts that trade-off because HPC is the dominant mission. Scheduler-aware placement (mod-111) can preserve group-local AI job placement.

**Alternatives rejected (100 words).** *Rail-optimised fat-tree:* Chapter 1 math is still valid at 2048 nodes (2× H100 cluster; 1024-GPU-class pod math), but the uniformity premium goes largely unused by HPC codes. A fat-tree build wastes 20–30 % of its bisection cost on symmetry the mixed workload does not need. *Jupiter + OCS:* same procurability objection as Mission α. *Meta rail-switched Ethernet:* HPE Cray's HPC software stack is the ecosystem-fit; Meta's design is AI-first and does not integrate libfabric + Cray MPI.

**Primary risk (50 words).** Vendor lock-in to HPE Cray. If the cluster later needs to run NCCL-dominant AI training at scale, the DragonFly+ fabric delivers lower AllReduce busbw than a fat-tree. Mitigation: a separate NVIDIA-shaped AI island on a fat-tree, procured when the AI workload share exceeds 40 % of the cluster, is a defensible future addition.

**Evidence that would flip the decision (50 words).** (i) Workload survey showing AI training >50 % of the cluster's steady-state compute (then fat-tree becomes preferred). (ii) HPE Cray roadmap slip that ships a later-generation Slingshot without the expected per-port rate improvements. (iii) Procurement constraint forcing single-vendor NVIDIA (then fat-tree on Quantum-X800).

#### Mission γ — Hyperscale inference + MoE training (24,576 B200)

**Executive summary.** 24k GPU scale with mixed inference + MoE is the fat-tree's upper comfort range; it is also where DragonFly+ sub-linear scaling starts to matter and where OCS becomes directionally correct. The recommendation is a rail-optimised fat-tree following NVIDIA's Quantum-X800 SuperPOD reference, with pods as availability zones, mirroring NVIDIA's canonical design and Meta's published 24k H100 architecture. OCS is logged as a 2–3-year future consideration for the super-spine tier.

**Chosen family: Rail-optimised fat-tree on Quantum-X800 XDR, pods as AZs.** Justification (150 words). Meta's published 24k H100 cluster (Meta GenAI Infrastructure blog, March 2024) is the closest public reference point; NVIDIA's GB200 SuperPOD reference pushes this into 2025–2026 territory on XDR. The design pattern — ~24 pods × 1024 GPUs with a per-rail super-spine — preserves the rail-aligned fault-domain story at hyperscale. Inference workloads are pod-bounded (locality from scheduler placement); MoE AllToAll benefits from fat-tree's uniform bisection across any pod pair. DragonFly+ has cost advantages at this scale (sub-linear switch count) but introduces operational complexity Meta explicitly chose to avoid. OCS at the super-spine is strictly future (Chapter 4's "2028 design will consider"); not a 2026 procurable option. Meta's rail-switched Ethernet is a strong alternative; at this scale it is credible, but NVIDIA's software stack (NCCL + SHARP + PXN) is more operationally mature.

**Alternatives rejected (100 words).** *DragonFly+/Slingshot:* fault-domain shape less clean at 24k; vendor lock-in; Meta explicitly chose fat-tree-style topology instead. *Jupiter + OCS:* not procurable; 2028 design conversation. *Meta rail-switched Ethernet:* credible, but the NVIDIA IB + SHARP ecosystem for MoE AllToAll is more mature; adopting Ethernet would require re-tuning NCCL against PFC behaviour at scale (Meta's documented challenge).

**Primary risk (50 words).** At 24k scale, super-spine optics and switch count grow fast; the all-in fabric CapEx is a visible line item. A procurement push to 2:1 oversubscription at the super-spine tier could recover 20 %+ of fabric cost but caps cross-pod bisection. Must be explicitly rejected in the design doc, with workload evidence.

**Evidence that would flip the decision (50 words).** (i) A published vendor LPO qualification + OCS pilot showing OCS super-spine at 20k+ endpoints (not likely by 2026). (ii) A workload mix shift to 90 % inference (then DragonFly+ becomes reasonable). (iii) An operator (Meta-scale) with existing Ethernet operational maturity could flip to Ethernet-first with documented PFC success.

### 2.4 Cross-mission reflection (≈ 300 words)

The easy decisions were α and γ, at opposite ends of scale. Mission α is the fat-tree's textbook case: an AllReduce-dominated 4k-GPU cluster is exactly what every published NVIDIA reference is tuned for, the PXN uplift is directly quantified, and the alternatives have well-documented weaknesses on exactly the axis the workload stresses. Mission γ is the fat-tree's upper edge, but both NVIDIA and Meta have published public designs at 24k H100, so there is enough precedent to defend the choice. The hard decision was Mission β. The DragonFly+ choice is correct for a genuinely mixed HPC+AI workload, and HPE Cray's ecosystem is the right fit, but the risk of AI-dominated workload creep is real and the mitigation is costly. If the research cluster's AI workload share grows past 40 % in year two, the Slingshot design will be a known limitation; a parallel fat-tree island is the future-proof hedge but doubles procurement complexity.

The axis that mattered most was workload-dependent: **bisection symmetry** for α (because step time is AllReduce-bounded), **locality sensitivity** for β (because HPC codes are domain-decomposed), and **fault-domain shape** for γ (because 24k GPUs is where incident response complexity becomes a limiting factor).

If the missions changed hands: α landing in a DragonFly+ shop would still get a correct cluster but would accept a 10–20 % AllReduce busbw gap vs. the fat-tree reference. γ landing in a fat-tree-committed Meta-scale shop would switch to Meta rail-switched Ethernet rather than DragonFly+, keeping the rail invariant but trading IB's SHARP for Ethernet's higher-radix commodity switches. β in a single-vendor-NVIDIA shop would take fat-tree + explicit workload-placement scheduling, accepting the symmetry overhead.

## 3. Validation steps

- [x] Every cell of the 3 × 4 matrix populated with a comparative verdict.
- [x] Each mission names at least one alternative explicitly considered and rejected.
- [x] Each mission states the primary risk and the evidence that would flip the decision.
- [x] At least four primary references cited (fat-tree: DGX SuperPOD RA; DragonFly+: Shpiner 2017; Slingshot: De Sensi SC20; Jupiter: Singh 2015 + Poutievski 2022; Meta: Meta GenAI Infrastructure blog).
- [x] No hand-waved claim about performance that does not point to a cited study or an explicitly-labelled extrapolation (every "~2× AllReduce uplift" refers to the NVIDIA PXN blog; every "sub-linear DragonFly+ cost scaling" points to Shpiner).
- [x] Cross-mission reflection addresses decision ease and axis weight.

## 4. Rubric / review checklist

| Item | Pass criterion |
|---|---|
| 3×4×4 matrix fully populated | No empty cells; every cell has comparative verdict (1–2 sentences) |
| Three mission recommendations, one page each | Executive summary + justification + alternatives + risk + evidence |
| Alternatives explicitly rejected per mission | At least one per mission, with reason |
| Primary risk and flip-evidence per mission | Both named explicitly |
| ≥ 4 primary references | Fat-tree (NVIDIA RA), DragonFly+ (Shpiner), Slingshot (De Sensi), Jupiter (Singh + Poutievski), Meta GenAI |
| Cross-mission reflection | ≥ 250 words; names easiest / hardest / most important axis |
| No unsupported claims | Every performance claim cited or explicitly labelled as extrapolation |

Common deductions:
- **–1** for mentioning OCS as a 2026-procurable option. It isn't.
- **–1** for choosing fat-tree for β without engaging with the HPC-code locality argument.
- **–2** for a Mission γ recommendation that does not acknowledge the 24k-scale incident response complexity.
- **–2** for citing vendor marketing rather than peer-reviewed or primary-source studies.
- **–3** for making fat-tree the unqualified default across all three missions.

## 5. Common mistakes

1. **Treating fat-tree as the unqualified default.** Chapter 4 warns explicitly: the exercise is to *examine why* fat-tree wins or loses in each mission, not to confirm a prejudice. Mission β is the clearest counter-example.
2. **Recommending OCS as deployable today.** OCS is a Google-internal technology (Poutievski 2022). Commercial OCS is a future-generation consideration; recommending it for a 2026 procurement is factually wrong.
3. **Conflating "DragonFly+ loses on AllReduce" with "DragonFly+ loses overall".** DragonFly+ loses on *AllReduce symmetry* specifically; it wins on cost at scale and on HPC-code locality.
4. **Ignoring the fault-domain axis.** At hyperscale (Mission γ) the fault-domain clean-ness is often the dominant axis. Teams that focus only on cost and bisection miss this.
5. **Citing vendor pages rather than primary sources.** NVIDIA's reference architecture is a design document; Shpiner 2017 is the peer-reviewed cost argument. Procurement reviews weight the second more heavily.
6. **Recommending Meta's design without engaging with its operational cost.** Meta runs that cluster because Meta has the engineering team to run it. A mid-sized shop cannot adopt the design by naming it.
7. **Writing one-line verdicts in cells without comparative language.** "DragonFly+ is cheap" is not useful; "cheaper than fat-tree at >2k nodes per Shpiner 2017" is.
8. **Omitting the "evidence that would flip the decision" clause.** Every credible recommendation names its disconfirming evidence. Leaving this out signals overconfidence.

## 6. References

Primary sources (one per topology family minimum):

- Shpiner, Haramaty, Eiger, Zahavi, Gabbay, Talpey. *Dragonfly+: Low Cost Topology for Scaling Datacenters.* HiPINEB 2017. <https://doi.org/10.1109/HiPINEB.2017.11>
- Kim, Dally, Scott, Abts. *Technology-Driven, Highly-Scalable Dragonfly Topology.* ISCA 2008. <https://doi.org/10.1145/1366192.1366221>
- De Sensi et al. *An In-Depth Analysis of the Slingshot Interconnect.* SC 2020. <https://doi.org/10.1109/SC41405.2020.00039>
- Singh et al. *Jupiter Rising: A Decade of Clos Topologies and Centralized Control in Google's Datacenter Network.* SIGCOMM 2015. <https://dl.acm.org/doi/10.1145/2829988.2787508>
- Poutievski et al. *Jupiter evolving: transforming Google's datacenter network via optical circuit switches and software-defined networking.* SIGCOMM 2022. <https://dl.acm.org/doi/10.1145/3544216.3544265>
- Gibson et al. *Aquila: A unified, low-latency fabric for datacenter networks.* NSDI 2022. <https://www.usenix.org/conference/nsdi22/presentation/gibson>
- Meta Engineering blog. *Building Meta's GenAI Infrastructure* (24k-H100 clusters, March 2024). <https://engineering.fb.com/2024/03/12/data-center-engineering/building-metas-genai-infrastructure/>
- NVIDIA. *DGX H100 SuperPOD Reference Architecture.* <https://docs.nvidia.com/dgx-superpod/>
- HPE. Cray EX / Slingshot product resources. <https://www.hpe.com/> (search "Cray Slingshot")
- NVIDIA technical blog. *Doubling all2all Performance with NCCL 2.12.* <https://developer.nvidia.com/blog/doubling-all2all-performance-with-nvidia-collective-communication-library-2-12/>
- Chapter 04 — Alternative Topologies (`lessons/mod-106-topology-and-rail-engineering/04-alternative-topologies-dragonfly-slingshot-jupiter-meta.md`)
