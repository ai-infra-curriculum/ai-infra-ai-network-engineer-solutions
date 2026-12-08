# Exercise 02 — InfiniBand vs. RoCEv2 vs. UEC Decision Drill — Reference Solution

## 1. Solution overview

The deliverable is a decision drill: given a cluster scenario (scale, timeline, vendor posture, operator skill base, roadmap concerns), pick one of three back-end RDMA fabric families and defend the choice with a trade-off matrix. The three options are:

- **InfiniBand (IB)** — governed by the InfiniBand Trade Association (IBTA). Link-layer credit-based flow control, native lossless, subnet-managed. Deep deployment history in HPC and large-scale AI training clusters.
- **RoCEv2 (RDMA over Converged Ethernet v2)** — defined in IBTA Annex A17. RDMA transport carried over UDP/IP on Ethernet; losslessness has to be engineered using PFC (IEEE 802.1Qbb) and ECN-driven congestion control (RFC 3168, usually DCQCN).
- **UEC (Ultra Ethernet)** — an industry consortium specification for a modern Ethernet transport purpose-built for AI/HPC workloads. Targets packet spraying, modern congestion control, and selective retransmission on commodity Ethernet.

A correct answer does not pick a universal winner. It identifies which axes dominate the decision (scale, timeline, vendor lock-in tolerance, existing operator skill, roadmap alignment) and matches those axes to a fabric. The drill mirrors real procurement conversations and ties into [[exercise-04-reference-architecture-comparative-read]].

## 2. Worked answer

### 2.1 Trade-off matrix

| Axis | InfiniBand | RoCEv2 (lossless Ethernet) | UEC-based Ethernet |
|---|---|---|---|
| **Standardization body** | IBTA | IBTA (RoCEv2 Annex A17) + IEEE 802.1 for Ethernet layer | Ultra Ethernet Consortium (industry spec) |
| **Flow control** | Credit-based, link-layer, natively lossless | PFC (IEEE 802.1Qbb) + ECN (RFC 3168); operator must engineer losslessness | Designed to move away from PFC dependency; details per UEC spec |
| **Congestion control** | IB-native (e.g., adaptive routing + congestion marking per IBTA) | DCQCN / HPCC / TIMELY families; vendor-specific tuning | Modern CC targeted at incast and small-flow AI traffic per UEC spec |
| **Subnet / fabric management** | Subnet Manager (SM); e.g., NVIDIA UFM in production | IP-level + vendor fabric managers; standard datacenter tooling | Ethernet management toolchain; UEC adds transport-level visibility |
| **Multi-tenant / routing posture** | Partition keys (P_Keys); SL/VL QoS | VLAN/VRF/EVPN; DSCP QoS; IP-layer isolation | Ethernet-native segmentation plus UEC transport features |
| **Operator skill alignment** | RDMA-specific; smaller talent pool | Large Ethernet operator base already knows the data plane | Ethernet operator base; new transport semantics to learn |
| **Ecosystem maturity (training-scale AI)** | Long track record at multi-thousand-GPU scale | Strong and growing, including spine-leaf Spectrum-X–class and Arista AI designs | Early; spec and silicon maturing — depends on product availability at purchase time |
| **Vendor diversity** | Narrow — dominated by one hyperscale-grade supplier | Broad — many switch and NIC vendors | Broad (goal of the consortium); actual availability varies by date |
| **Roadmap risk** | Tied to IBTA + dominant vendor roadmap | Tied to Ethernet roadmap; mature | Bet on consortium delivery; upside if timeline matches your build |

> Where the matrix refers to specific generational link speeds, IB/Ethernet port widths, or exact congestion-control algorithm revisions, anchor those to the current spec before quoting them in a design doc — cite the specific IBTA, IEEE 802.1, and UEC spec revisions used.

### 2.2 Decision heuristics (the drill output)

For each scenario the learner receives, they should answer with: **(a) choice, (b) top three deciding axes, (c) residual risks, (d) exit ramp.**

**Heuristic 1 — "Ship a 1,000–4,000 GPU training cluster this fiscal year; team has HPC history; vendor-single-sourcing acceptable."**

- **Choice:** InfiniBand.
- **Top axes:** Ecosystem maturity at scale; operator familiarity with SM/UFM; native losslessness lowers time-to-steady-state.
- **Residual risk:** Vendor concentration.
- **Exit ramp:** Dual-plan NICs/switches so a future pod can be RoCEv2 or UEC without re-cabling the server side.

**Heuristic 2 — "Multi-vendor Ethernet shop already runs EVPN/VXLAN leaf-spines; AI cluster must integrate with corporate segmentation; comfortable tuning PFC/ECN."**

- **Choice:** RoCEv2 on lossless Ethernet.
- **Top axes:** Vendor diversity; operator skill reuse; IP-layer integration with the rest of the datacenter.
- **Residual risk:** PFC storms, deadlocks, and misconfigured ECN thresholds degrading tail latency — these are classic RoCEv2 failure modes.
- **Exit ramp:** Keep the physical Ethernet plant; migrate transport to UEC as silicon matures.

**Heuristic 3 — "Build target is 18–30+ months out; procurement explicitly wants an open, multi-vendor AI transport and is willing to carry early-adopter risk."**

- **Choice:** UEC-based Ethernet, subject to silicon and switch availability on the build date.
- **Top axes:** Roadmap alignment; openness; the design pain points UEC is explicitly trying to fix (incast, PFC dependency, small-flow handling).
- **Residual risk:** Timeline and compatibility uncertainty; software-stack (NCCL/RCCL/libfabric) support maturity at your build date.
- **Exit ramp:** If UEC silicon slips, fall back to RoCEv2 on the same Ethernet plant with tuned DCQCN; re-evaluate at the next refresh.

**Heuristic 4 — "Mixed inference + training fleet; AI traffic shares the datacenter with other services."**

- **Choice:** RoCEv2 (or UEC when available), not InfiniBand.
- **Top axes:** Integration with shared datacenter fabric; multi-tenant isolation via VRF/EVPN; operator skill reuse.
- **Residual risk:** Noisy-neighbor interference on shared plant.
- **Exit ramp:** Carve out a dedicated AI VRF / dedicated spine if interference becomes measurable.

### 2.3 Deciding axes, ranked (the "which column do I look at first" rubric)

1. **Build-date and spec maturity.** If UEC silicon is not shipping in your target timeline, remove that column. Decide between IB and RoCEv2.
2. **Operator talent and tooling.** SM/UFM vs. EVPN/VXLAN competence drives first-year reliability more than most pre-build papers suggest.
3. **Scale and workload shape.** Multi-thousand-GPU training with heavy all-reduce has historically favored IB's lossless defaults. Mixed inference and smaller training clusters commonly run RoCEv2.
4. **Vendor-diversity requirement.** A hard "no single-vendor" rule eliminates IB.
5. **Integration with the rest of the datacenter.** If AI traffic must share plant with corp/service networks, Ethernet-based options dominate.
6. **Blast-radius / fault-isolation posture.** Partitioning (IB P_Keys) vs. VRF/EVPN (Ethernet) are both workable; they are not interchangeable without a concrete tenancy model.
7. **Roadmap tolerance.** Will you re-cable in three years? That changes the weight on #1 significantly.

### 2.4 What the worked drill looks like in deliverable form

Learners submit, per scenario:

```
Scenario:          <one-paragraph context>
Chosen fabric:     IB | RoCEv2 | UEC
Top 3 axes:        1) ...  2) ...  3) ...
Residual risks:    <2–4 bullets, each with a detection signal>
Exit ramp:         <what you preserve so the next refresh can switch>
Open questions:    <explicit unknowns that need procurement / vendor input>
```

## Implementation

To run the decision drill:

1. **Lock the scenario inputs first** — scale (GPU count, pod count), build date, vendor-diversity constraint, operator skill base, integration posture. Without these, the drill devolves into generic preference.
2. **Fill the trade-off matrix** (section 2.1) using primary sources (IBTA, IEEE 802.1, UEC, RFC 3168). Leave date-sensitive cells as parameters and note the cutoff date.
3. **Run the ranked axes** (section 2.3) top-down against the scenario to narrow the candidate set, then apply the matching heuristic from section 2.2.
4. **Write the deliverable in the fixed shape** (section 2.4): choice, top three deciding axes, residual risks, exit ramp, open questions. Reviewers grade against this structure.
5. **Re-verify UEC maturity and vendor product availability on the delivery date** before publishing a UEC recommendation; a drill signed six months ago may now point at a shipping product (or a slipped one).

## 3. Validation steps

1. **Each axis in the trade-off matrix cites a standard, consortium, or an explicitly labeled operator judgement.** No invented performance numbers.
2. **The learner does not declare a universal winner.** The answer varies with the scenario.
3. **For every chosen fabric, the learner names at least one residual risk and one exit ramp.** This checks that they understand the choice is reversible only at a cost.
4. **The learner distinguishes link-layer losslessness (IB) from engineered losslessness (RoCEv2 with PFC/ECN).** This is the single most common point of confusion.
5. **RoCEv2 answers acknowledge PFC's failure modes (head-of-line blocking, deadlock, pause frames propagating).** An answer that treats RoCEv2 as "lossless Ethernet, done" is incomplete.
6. **UEC answers acknowledge timeline and silicon-availability risk** rather than treating it as drop-in available today. Re-check UEC specification publication status and vendor product availability as of the exercise delivery date.

## 4. Rubric / review checklist

| Criterion | 0 — missing | 1 — partial | 2 — complete |
|---|---|---|---|
| Trade-off matrix covers all three fabrics on the same axes | Only one or two fabrics | All three but axes inconsistent | All three on identical axes |
| Flow-control distinction (link-layer vs. PFC+ECN vs. UEC transport) | Not addressed | Mentioned | Clearly contrasted with failure modes |
| Picks different fabrics in different scenarios | Picks one globally | Picks differently but no rationale | Picks differently with named deciding axes |
| Residual risks named per choice | None | Only one scenario | All scenarios |
| Exit ramp / reversibility addressed | None | Only one scenario | All scenarios |
| Grounds claims in IBTA / IEEE 802.1 / UEC / RFC primary sources | None | Mix | Every non-operator claim cited |
| Flags date-sensitive items (UEC maturity, vendor availability) as parameters | Not flagged | Mentioned once | Flagged wherever date-sensitive |

**Passing bar:** ≥ 10 / 14 and both "flow-control distinction" and "exit ramp" scored ≥ 1.

## 5. Common mistakes

- **"InfiniBand is always faster."** Line rates per generation are set by the respective specs (IBTA for IB, IEEE 802.3 families for Ethernet). Confusion arises because deployed IB and Ethernet gear in a given year may not match on port speed — the comparison must be against *concurrently available* generations.
- **"RoCEv2 just works out of the box."** PFC storms, head-of-line blocking, mis-tuned ECN thresholds, and asymmetric configs across a leaf-spine are routine failure modes documented across vendor guides. The mitigation is engineering effort, not a default.
- **"UEC replaces RoCEv2 today."** UEC is a spec and consortium; actual replacement depends on silicon, NIC firmware, switch firmware, and software-stack support at the build date.
- **Picking based on raw bandwidth.** AI collective performance is driven by tail latency, incast behavior, and congestion-control response — not by advertised port speed alone.
- **Ignoring the people axis.** A clean fabric design that your team cannot operate on day one is worse than a slightly less clean design they can.
- **Treating the scheduler/collective stack as fabric-neutral.** NCCL/RCCL/libfabric have different maturity on each transport; this is a legitimate deciding axis for some scenarios.

## 6. References

- **IBTA — InfiniBand Trade Association.** Primary standard for InfiniBand and RoCEv2 (RoCEv2 is defined in Annex A17 to the IBTA spec). <https://www.infinibandta.org/>
- **IEEE 802.1** working group — Ethernet bridging and data-center bridging (DCB) features used by RoCEv2, including 802.1Qbb (PFC) and 802.1Qau (QCN). <https://1.ieee802.org/>
- **IETF RFC 3168 — The Addition of Explicit Congestion Notification (ECN) to IP.** <https://www.rfc-editor.org/rfc/rfc3168>
- **Ultra Ethernet Consortium (UEC).** Consortium charter, participating members, and published specifications. <https://ultraethernet.org/>
- **NIST AI Risk Management Framework.** Framing for how transport-layer choices propagate into AI system risk (availability, measurability, accountability). <https://www.nist.gov/itl/ai-risk-management-framework>
- **OWASP ML Security Top 10** and **MITRE ATLAS** — relevant when weighing multi-tenant isolation and network-layer threats across the three transports. <https://owasp.org/www-project-machine-learning-security-top-10/>, <https://atlas.mitre.org/>
- Vendor and practitioner reference architectures (e.g., NVIDIA Spectrum-X, Arista AI reference designs, HPE/Cray Slingshot, DGX SuperPOD IB designs) — consult for concrete topology templates and tuning guidance; treat them as practitioner examples rather than standards, and verify each claim against the most current published guide at review time.
