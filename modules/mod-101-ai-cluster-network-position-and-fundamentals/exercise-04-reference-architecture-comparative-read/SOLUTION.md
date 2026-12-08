# Exercise 04 — Reference-Architecture Comparative Read — Reference Solution

## 1. Solution overview

The deliverable is a structured comparative read of two or more **published AI-cluster reference architectures**. The output has four parts:

1. A one-page summary of each reference architecture the learner selected.
2. A side-by-side comparison on a fixed set of axes.
3. A "what I would adopt / adapt / reject" decision log for a hypothetical cluster of the learner's chosen scale.
4. An open-questions list that would go to the vendor and to internal stakeholders before committing.

The exercise is not about memorizing one vendor's design. It is about building the reading muscle: when a new reference architecture lands, the learner can extract the parts that matter for their own cluster in a bounded amount of time, without copying the vendor's assumptions about scale, workload mix, or operator skill.

A correct answer is explicit about: which claims come from the reference architecture itself (cited), which claims come from the standards those architectures implement (cited), and which claims are the learner's judgement (labeled).

Pairs well with [[exercise-02-ib-vs-rocev2-vs-uec-decision-drill]] (transport choice) and [[exercise-01-ai-cluster-fabric-stack-diagram]] (layer structure).

## 2. Worked answer

### 2.1 Reference-architecture candidate list

Learners pick at least two from the following classes. Use the vendor's currently published guide; do not rely on secondhand summaries.

- **InfiniBand-based large-training designs** — vendor-published SuperPOD-class reference architectures (NVIDIA DGX SuperPOD / HGX reference designs). Characteristically: rail-optimized topology, SHARP-aware collective design, UFM for subnet management.
- **Lossless-Ethernet RoCEv2 designs** — Spectrum-X–class and Arista-AI-class reference designs. Characteristically: leaf-spine Ethernet with PFC + ECN tuning, adaptive routing, telemetry via gNMI/streaming.
- **HPC-origin Ethernet designs** — HPE/Cray Slingshot-based reference designs. Characteristically: Ethernet-compatible transport with HPC-focused congestion control.
- **Hyperscaler-published designs** — AI-cluster architecture papers and blog posts from the large cloud providers, treated as practitioner examples.
- **VeriSwarm practitioner implementation notes** — may be cited only as a *practitioner* example per the source policy; not a standard.

> Pick vendor-current revisions. Reference architectures update frequently — anchor every cited architecture claim to the vendor's current revision at the time of review, and reject stale references in the learner's submission.

### 2.2 Fixed comparison axes

Use the same axes across every reference architecture so the comparison is apples-to-apples.

| Axis | What to extract |
|---|---|
| **Scale envelope** | Smallest and largest pod sizes documented; GPU count per pod; how many pods compose a "superpod" |
| **Back-end transport** | IB / RoCEv2 / UEC / other; which standard body and revision |
| **Topology** | Fat-tree / rail-optimized / dragonfly+ / torus; oversubscription ratios |
| **Rail design** | Is there a rail concept? How are per-GPU NICs mapped to switch rails? |
| **Storage fabric** | Shared with back-end or separate plane; RDMA path; GPUDirect Storage support |
| **Flow control / congestion control** | IB credit-based / PFC + ECN (which algorithm) / UEC CC |
| **Collective stack** | NCCL / RCCL / MSCCL / SHARP integration; topology-aware collective hints |
| **Observability** | Counters exposed; telemetry stack recommended; SLI examples |
| **Multi-tenant isolation** | P_Keys / VRF / EVPN / VLAN; tenant blast radius |
| **Scheduler integration** | Slurm / Kubernetes recommendations; topology plug-in support |
| **Cabling / optics** | Cable lengths and optics classes; power and heat implications |
| **Opinionated assumptions** | What the architecture *requires* operationally (skills, vendor commitments, change-mgmt cadence) |

### 2.3 Side-by-side template (fill in from the chosen architectures)

```
Axis                    | Architecture A                | Architecture B                | Architecture C
------------------------|-------------------------------|-------------------------------|------------------
Scale envelope          | <cite A>                      | <cite B>                      | <cite C>
Back-end transport      | IB (IBTA rev <x>)             | RoCEv2 (IBTA Annex A17 + ...) | <...>
Topology                | Rail-optimized fat-tree       | Leaf-spine, <os ratio>        | <...>
Rail design             | Per-GPU rail, N switches      | Per-GPU rail, N switches      | <...>
Storage fabric          | Shared / Dedicated            | Shared / Dedicated            | <...>
Flow / congestion ctrl  | Credit-based link-layer       | PFC + DCQCN                   | <...>
Collective stack hints  | SHARP-aware, NCCL tuned       | NCCL on Ethernet, adaptive    | <...>
Observability           | UFM + streaming telemetry     | Switch gNMI + NIC counters    | <...>
Isolation               | P_Keys                        | VRF/EVPN                      | <...>
Scheduler recs          | Slurm topology plugin         | k8s + device plugin           | <...>
Cabling / optics        | <cite>                        | <cite>                        | <...>
Opinionated assumptions | Single-vendor SM/UFM op model | Multi-vendor Ethernet shop    | <...>
```

Numeric fields (pod size, oversubscription, port count, line rate) must cite the specific document and revision — not a general "vendor says so." Confirm each cited numeric against the actual document revision at review time.

### 2.4 Decision log (what the learner adopts / adapts / rejects)

For the hypothetical target cluster, the learner writes, per architecture:

- **Adopt:** parts that drop in directly. Example: "Adopt rail-optimized topology from Architecture A; it matches our workload mix of large data-parallel jobs."
- **Adapt:** parts that need modification. Example: "Adapt the leaf-spine design from Architecture B but reduce oversubscription from <x> to <y> given our tail-latency sensitivity."
- **Reject:** parts that do not apply. Example: "Reject Architecture A's single-vendor UFM assumption; we have a multi-vendor mandate."
- **Defer:** parts dependent on data we do not yet have. Example: "Defer a decision on UEC adoption until we have silicon availability for our build date (see [[exercise-02-ib-vs-rocev2-vs-uec-decision-drill]])."

Each row carries: the citation, the local constraint it conflicts or aligns with, and the artifact it will influence (topology map, BoM, operability runbook).

### 2.5 Open-questions list

The strongest submissions include an explicit "what I would ask next" list. Example rows (not an exhaustive answer — this is the shape):

- "What is the documented failure mode when a rail switch goes down mid-training, and does the architecture require a specific NCCL recovery setting?"
- "At the stated oversubscription ratio, what is the measured tail latency for a <X>-GPU all-reduce of size <Y>?"
- "How does the architecture handle a mixed inference + training workload on the same fabric?"
- "What is the recommended cable length budget, and does it fit our row pitch?"
- "What skill gap does this architecture assume on the operations team?"

### 2.6 Walk-through example (illustrative only — do not copy without re-verifying)

> Example rows below are illustrative. They show the *shape* of a correct answer, not a canonical comparison. Each cell must be filled from the vendor's current document before a learner submits.

```
Scenario: 2,048 GPU training cluster, multi-tenant, 24-month build horizon.

Architecture A (IB-based SuperPOD class):
  Adopt:  rail-optimized topology; SHARP-aware collective hints.
  Adapt:  reduce pod size from the reference maximum to match power/thermal budget.
  Reject: single-vendor SM/UFM-only operator assumption (multi-vendor mandate).
  Defer:  cabling plan pending floor survey.

Architecture B (RoCEv2 lossless Ethernet):
  Adopt:  leaf-spine topology; VRF-based tenant isolation.
  Adapt:  DCQCN thresholds; aim for measured incast behavior, not defaults.
  Reject: generic DCB recipe that does not call out PFC-storm mitigation.
  Defer:  UEC migration plan; preserve Ethernet plant to keep the option open.

Decision: pilot pod on Architecture B; shadow-design on Architecture A for comparison.
Open questions: 5 questions (see list above).
```

## Implementation

To produce the comparative read:

1. **Pick two or more reference architectures** from section 2.1, each at its currently published revision; record the document identifier and publication date for citation up front.
2. **Fill the side-by-side template** (section 2.3) on the fixed axes from section 2.2. If an axis is not addressed by a document, mark it unknown rather than guessing or extrapolating from another vendor's design.
3. **Define the target scenario** (scale, workload mix, operator skill, build timeline) before writing the decision log; adopt / adapt / reject only makes sense against a concrete scenario.
4. **Write the decision log** (section 2.4) one entry per architecture; each row names the local constraint it meets or conflicts with and the artifact it will influence (topology map, BoM, operability runbook).
5. **Build the open-questions list** (section 2.5) — a clean comparison with zero open questions is almost always incomplete. Route each question to the responsible vendor SE or internal stakeholder.
6. **Label every citation** as standard, vendor-architecture, or practitioner so a reviewer can trace each claim to the correct class of source.

## 3. Validation steps

1. **At least two reference architectures are compared on the same axes.** No "A has X, B has Y, C has Z-but-different" asymmetry.
2. **Every cited architectural claim resolves to a currently published document from the vendor or consortium.** Stale documents are flagged.
3. **Standards references (IBTA, IEEE 802.1, UEC, RFCs) are distinct from vendor-architecture references.** Learners do not conflate "the standard says" with "the vendor says."
4. **The decision log names a target cluster scale, workload mix, and operator-skill assumption.** Without those, "adopt / adapt / reject" is meaningless.
5. **The open-questions list is non-empty** and would be sent to a vendor SE or internal stakeholder as-is.
6. **VeriSwarm or other practitioner notes are labeled as practitioner examples,** not as standards.
7. **Numeric claims trace to a specific document revision** or are marked as parameters.

## 4. Rubric / review checklist

| Criterion | 0 — missing | 1 — partial | 2 — complete |
|---|---|---|---|
| ≥ 2 reference architectures compared on identical axes | 1 architecture or inconsistent axes | 2+ but axes slip | 2+ with identical axes |
| Cites current published documents | Uncited / stale | Mix | Every citation current and attached to the claim it supports |
| Separates standards vs. vendor-architecture claims | Conflated | Mostly | Fully separated |
| Decision log is anchored to a target cluster scenario | No scenario named | Scenario thin | Scenario includes scale, workload mix, operator-skill assumption |
| Adopt / adapt / reject each appear in the decision log | Only "adopt" | Two of three | All three (defer optional but common) |
| Open-questions list present and specific | None | Generic | ≥ 3 questions, specific to the architectures compared |
| Labels non-standard sources as practitioner examples | Treated as standards | Mixed | Labeled correctly |
| No invented numerics | Invented or unsourced | Mixed | All numerics sourced or marked as parameters |

**Passing bar:** ≥ 11 / 16 and both "cites current documents" and "no invented numerics" scored ≥ 1.

## 5. Common mistakes

- **Copying one vendor's architecture verbatim.** A reference architecture encodes that vendor's assumptions about scale, workload, and skill. Dropping it into a different context without adaptation is a classic over-commitment.
- **Comparing architectures on different axes.** "Architecture A is faster, Architecture B is cheaper, Architecture C is more open" is not a comparison — it is three unrelated observations. Fix the axes first.
- **Treating the vendor diagram as the standard.** Vendor diagrams implement standards; they are not the standards themselves. Separate the citations.
- **Ignoring operator-skill assumptions.** A rail-optimized IB fabric and a multi-vendor Ethernet fabric demand different day-two skills. The decision log must name this.
- **No open questions.** A clean comparison with no open questions is almost always incomplete; real builds surface a long question list.
- **Invented numbers.** Line rates, oversubscription ratios, cable lengths, and pod sizes must come from the current document — otherwise they must be parameters in the design, not facts.
- **Using VeriSwarm (or any practitioner source) as a standard.** Per the source policy, practitioner examples can illustrate implementation; they do not substitute for IBTA / IEEE / UEC / RFC primary sources.

## 6. References

- **InfiniBand Trade Association (IBTA)** — primary spec for InfiniBand and RoCEv2 (RoCEv2 defined in Annex A17). <https://www.infinibandta.org/>
- **IEEE 802.1** — Ethernet bridging and data-center bridging standards including 802.1Qbb (PFC). <https://1.ieee802.org/>
- **IETF RFC 3168** — ECN for IP, underpinning DCQCN-style congestion control on RoCEv2. <https://www.rfc-editor.org/rfc/rfc3168>
- **Ultra Ethernet Consortium (UEC)** — consortium spec for AI/HPC-oriented Ethernet transport. <https://ultraethernet.org/>
- **NIST AI Risk Management Framework** — framing for evaluating reference architectures against reliability, measurability, and governance requirements. <https://www.nist.gov/itl/ai-risk-management-framework>
- **OWASP ML Security Top 10** and **MITRE ATLAS** — threat-model framing for multi-tenant isolation and cluster boundary controls. <https://owasp.org/www-project-machine-learning-security-top-10/>, <https://atlas.mitre.org/>
- Vendor and practitioner reference architectures — NVIDIA DGX SuperPOD / HGX / Spectrum-X; Arista AI designs; HPE/Cray Slingshot; VeriSwarm implementation notes (practitioner-only). Cite the current revision in the deliverable; confirm the revision and publication date of every vendor architecture cited and reject stale references at review.
