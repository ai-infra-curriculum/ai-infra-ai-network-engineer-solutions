# exercise-03: IB vs. Ethernet vs. UEC Build-vs-Buy Matrix — Solution

## 1. Solution overview

The programme-level question this exercise answers is not *"which
fabric is fastest?"* — it is *"which fabric, at which commercial and
operational model, matches the organisation's actual constraints?"*
The three options the learner must compare are:

- **InfiniBand (IB)**, as specified by the InfiniBand Trade
  Association (IBTA) and primarily delivered as an integrated stack
  (NICs, switches, subnet manager, collective offload) from a single
  vendor ecosystem.
- **Lossless Ethernet with RoCEv2** (RDMA over Converged Ethernet,
  v2), specified by IBTA Annex A17 and layered on top of IEEE 802.1
  PFC / ETS and IETF ECN / DCQCN-style congestion control. Available
  across multiple switch and NIC vendors and multiple network
  operating systems (NVIDIA Cumulus, Arista EOS, Cisco NX-OS, SONiC
  on Broadcom).
- **Ultra Ethernet Consortium (UEC)**, a Linux Foundation project
  founded in 2023 to define an open, modern transport for AI/HPC on
  Ethernet. UEC 1.0 specifications were published in 2025 and the
  first UEC-compliant silicon and NICs are shipping now; the
  programme-level decision today is whether to adopt early, plan
  adoption on a named timeline, or wait.

The deliverable is a *matrix* with a *decision*. The matrix is the
evidence; the decision is the point. A matrix without a recommended
option is a shopping list, not a decision tool.

Programme-level, "build vs. buy" means three things in sequence:

1. **Fabric standard** — which specification governs the wire
   (IB spec, IBTA RoCEv2, UEC transport).
2. **Component sourcing** — one-vendor integrated stack vs. multi-
   vendor disaggregated (switch from vendor A, NIC from vendor B,
   NOS from vendor C).
3. **Operations model** — bought as a managed platform, bought as
   components and operated in-house, or built on open-source NOS
   with in-house engineering.

Learners frequently conflate these three. The matrix below keeps them
separate.

## 2. Worked matrix and recommendation — implementation

### 2.1 Setup: the scenario the matrix is scored against

Before the matrix can be scored, write down the *scenario* — the
constraints the fabric must satisfy. The one below is the reference
scenario used in this solution; a learner's matrix will score
differently if the scenario is different, which is the point.

**Reference scenario (Pod-A1).**
- 128 GPU nodes, 8 GPUs per node, 1 NIC per GPU, rail-optimised.
- Primary workload: dense pre-training all-reduce + all-gather with
  tens-of-thousands of ranks within a job.
- Single-tenant for the first year; multi-tenant within 24 months.
- Vendor-support obligations: must have a named 24×7 TAC relationship
  with SLA.
- In-house staffing: four fabric engineers, two of whom have
  production-grade IB experience, three with lossless-Ethernet
  experience, none with UEC experience.
- Procurement lead time: 20 weeks for NICs/switches as of the
  roadmap date (ex-02).

### 2.2 The three technology axes (what the wire looks like)

| Dimension | InfiniBand (IBTA) | Lossless Ethernet + RoCEv2 (IBTA Annex A17) | Ultra Ethernet (UEC 1.0, 2025) |
| --- | --- | --- | --- |
| Governing spec | IBTA | IBTA (Annex A17) over IEEE 802.1 + IETF | UEC (Linux Foundation project) |
| Congestion control | Credit-based link-level (lossless by design) + optional adaptive routing | PFC (IEEE 802.1Qbb) + ECN + DCQCN-family vendor algorithms | UEC-specified transport with per-packet spraying + modern CC; detailed CC scheme per UEC 1.0 spec |
| Multipathing | Static/adaptive routing per fabric vendor | ECMP + packet spraying support varies by NIC/NOS | Per-packet spraying is first-class in the UEC transport |
| Isolation primitive | Partition keys (pKey), QoS SLs, VLs | VRF + VLAN + pKey-style via DPU/PEP (mod-110) | Per-UEC-spec virtual-fabric primitives |
| Collective offload | SHARP-class in-network reductions (vendor-specific) | Available from some vendors; feature parity varies | UEC spec defines in-network compute primitives; vendor availability early |
| Vendor count (switch silicon + NICs available on market) | Few (dominated by one ecosystem) | Many (Broadcom, Marvell, others on switch side; multiple NIC vendors) | Growing; <!-- source-pending: current UEC-conformant vendor count --> |
| Debugging surface (engineer view) | Dedicated IB tools (`ibdiagnet`, UFM); different mental model from Ethernet | Standard Ethernet tooling (`ethtool`, switch CLI, gNMI) | Standard Ethernet tooling + UEC-defined counters |
| Maturity in AI training at > 10k GPU scale | High — longest production track record | High — multiple hyperscalers run RoCE at scale | Early — <!-- source-pending: public production deployments at scale --> |

Do not score this section — it is the *physics* column. The matrix
scores the combination of physics × sourcing × operations.

### 2.3 Build-vs-buy sub-axes

Within each technology, three sourcing models are possible. Not all
combinations are feasible today.

| Sourcing model | IB | Lossless Ethernet + RoCEv2 | UEC |
| --- | --- | --- | --- |
| **Buy integrated** (single-vendor stack: switches + NICs + fabric manager + support) | Primary model today | Available from several vendors | Available from UEC-member vendors; <!-- source-pending: current integrated-stack SKUs --> |
| **Mix-and-match** (multi-vendor NIC/switch/NOS) | Not typical | Common (Broadcom silicon + multiple NOS + multiple NIC vendors) | Emerging; interoperability certification programmes <!-- source-pending: current UEC interop status --> |
| **Open NOS on whitebox** (SONiC on Broadcom, DENT, etc.) | Not applicable | Well-trodden path; SONiC community release 202405 etc. | Not yet production-mature; <!-- source-pending --> |

### 2.4 Operations model sub-axes

Independent of sourcing model: who runs it?

| Operations model | Fit for IB | Fit for RoCE | Fit for UEC |
| --- | --- | --- | --- |
| Vendor-managed platform | Available from fabric vendors; highest cost | Available; a few hyperscale-oriented offerings | Emerging |
| In-house with vendor TAC | Standard path | Standard path | Possible but engineers carry the specification learning cost |
| In-house on open NOS | N/A | Mature on SONiC + whitebox | Not yet |

### 2.5 Scoring the reference scenario

For the reference scenario in §2.1, score each (fabric × sourcing ×
ops) combination on five programme-level criteria. Weights reflect
the scenario; different scenarios would re-weight.

| Criterion | Weight | Why it matters in the reference scenario |
| --- | --- | --- |
| C1 Scale-day-1 reliability (does it work at > 1k GPUs on day one?) | 25% | Pre-training needs full-scale on day one. |
| C2 Isolation story (ready for the 24-month multi-tenant target) | 20% | Charter (ex-01) commits to multi-tenant Y2. |
| C3 Vendor diversity / lock-in exposure | 15% | Programme cost of single-vendor compromise. |
| C4 Operational fit (match to in-house skill mix) | 20% | 2 IB-experienced, 3 RoCE-experienced, 0 UEC-experienced. |
| C5 Lead-time and procurement feasibility | 10% | 20-week lead; adoption of brand-new silicon extends lead. |
| C6 Standards openness / forward-compatibility | 10% | Where is the industry heading beyond a 3-year horizon. |

Scored 1–5 (5 = best fit); weighted scores shown.

| Option | C1 | C2 | C3 | C4 | C5 | C6 | Weighted |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **A. IB, buy integrated, in-house + TAC** | 5 | 5 | 2 | 4 | 3 | 3 | 3.90 |
| **B. RoCE on open NOS (SONiC on Broadcom), in-house** | 4 | 4 | 5 | 4 | 4 | 4 | 4.10 |
| **C. RoCE, buy integrated, in-house + TAC** | 5 | 4 | 3 | 5 | 3 | 3 | 3.95 |
| **D. UEC, buy integrated, in-house + TAC (early-adopter)** | 2 | 3 | 3 | 2 | 2 | 5 | 2.70 |
| **E. UEC, mix-and-match (early-adopter)** | 1 | 2 | 4 | 1 | 2 | 5 | 2.15 |

Reasoning (so a reviewer can disagree with the numbers, not with the
reasoning):

- **A.** Pre-training at scale on IB is the default reference
  architecture across hyperscale AI training. C3 is the drag —
  single-vendor stack exposes the programme to a vendor-side
  roadmap shock.
- **B.** Multi-vendor Ethernet + RoCE on SONiC is the strongest fit
  for the in-house staffing mix and gives the lowest vendor-lock-in
  exposure. The drag is C1 — the team owns more of the integration
  work at day one.
- **C.** Buying a RoCE reference design keeps the staffing and scale
  advantages but re-introduces lock-in that B avoided.
- **D, E.** UEC is the right destination at horizon 3+ years; for a
  day-one programme in the reference scenario it scores poorly
  because none of the fabric engineers has production UEC
  experience, and public, > 10k-GPU UEC deployments are not yet
  widely documented.

### 2.6 Recommendation

For the reference scenario: **B (RoCE on open NOS, in-house)** with a
concrete 18-month exit option to UEC.

Why this is the recommendation and not a tie-break between B and C:

- B wins on C3 (vendor diversity) and C6 (forward compatibility)
  without losing points on C4 (the three RoCE-experienced engineers).
- The exit option matters: an open-NOS fabric can switch to
  UEC-conformant silicon when it matures far more cheaply than an
  integrated-stack fabric can. Programme optionality has monetary
  value.

Caveats to record alongside the recommendation:

- If the organisation acquires a workload that is *already* IB-tuned
  (ported models that rely on SHARP, for instance), re-score — C1
  and C4 will shift towards A.
- If the UEC vendor landscape and public deployment evidence change
  materially during the roadmap horizon (ex-02), re-score D and E.
- The recommendation is for Pod-A1 specifically. A storage-fabric
  or inter-DC decision scores on different weights.

A *good* matrix result looks like this: a clearly-labelled winner, a
runner-up explicitly rejected with reasons, and the two or three
observable conditions that would cause the team to re-run the matrix.

### 2.7 Common pitfalls when scoring

- Letting one dimension dominate ("but IB is faster") when the
  scenario's bottleneck is somewhere else entirely.
- Giving the UEC options a courtesy 3/5 across the board; UEC is not
  bad, it is early, and *early* scores lower on *day-one* criteria
  and higher on *horizon* criteria. Score each criterion
  independently.
- Missing the ops-model axis: the same silicon with a vendor-managed
  operations model scores differently from the same silicon with
  in-house ops.

## 3. Validation steps

A learner submission is valid if a reviewer can confirm all of:

1. A *scenario* section is present with constraints the matrix is
   scored against (workload, scale, tenancy, staffing, lead time).
2. The three technology options (IB, RoCE, UEC) are each described
   on the wire-level axes: governing spec, congestion control,
   isolation primitive, collective offload. No invented spec
   versions or percentages.
3. A sourcing axis is present (integrated vs. mix-and-match vs. open
   NOS) and the submission notes which combinations are not feasible
   today.
4. An operations axis is present (vendor-managed, in-house + TAC,
   open NOS in-house) and each combination is marked as a fit.
5. A scoring table is present with named criteria, explicit weights
   that sum to 100%, and 1–5 scores per cell. The weights match the
   scenario's constraints.
6. A recommendation is stated, with a runner-up explicitly rejected
   and the observable conditions that would cause a re-score.
7. Any factual claim about vendor count, specific standards versions,
   or current public deployments is cited; unknowns are marked
   `<!-- source-pending: ... -->` rather than invented.

## 4. Rubric / review checklist

| #   | Criterion | Weight |
| --- | --- | --- |
| R1  | Scenario section defines workload, scale, tenancy, staffing, procurement lead. | 10% |
| R2  | Technology-axis table covers the three options (IB, RoCEv2, UEC) on at least five wire-level dimensions. | 15% |
| R3  | Sourcing-model axis distinguishes integrated, mix-and-match, and open-NOS; infeasible cells are marked. | 10% |
| R4  | Operations-model axis separates vendor-managed, in-house + TAC, and in-house on open NOS. | 10% |
| R5  | Scoring criteria are named with weights that sum to 100% and match the scenario's constraints. | 15% |
| R6  | Each option's score is justified with a sentence a reviewer can disagree with. | 10% |
| R7  | A recommendation is stated, with a runner-up rejected and re-score conditions listed. | 15% |
| R8  | Facts about standards, vendors, or deployments are cited or marked `<!-- source-pending: ... -->`. | 10% |
| R9  | The submission names at least one AI RMF or MITRE ATLAS entry that bears on the choice (e.g., vendor supply-chain risk). | 5% |

Pass bar: ≥ 70% total *and* R5 (weighted criteria) and R7
(recommendation with re-score conditions) both scored. Those two make
the matrix a decision tool instead of a wall chart.

## 5. Common mistakes

- **No scenario.** Scoring IB vs. RoCE vs. UEC without a named
  scenario produces the same answer every programme reaches
  independently — and the same answer is wrong for most of them.
- **Scoring on gut not on criteria.** Gut rankings are useful for
  sanity-checking a weighted matrix, not for producing one.
- **Weights that do not match the scenario.** A scenario that
  emphasises multi-tenant Y2 and gives C2 only 5% is not a matrix a
  stakeholder would sign.
- **Treating UEC as a known unknown and leaving it out.** The
  decision is "adopt now / plan / wait"; omitting UEC from the
  matrix presupposes the answer.
- **Combining sourcing and operations into one column.** "Cumulus
  integrated" is not a comparable row to "SONiC in-house"; they are
  two separate axis values.
- **Inventing vendor-ecosystem numbers.** "28% of clusters use RoCE"
  without a citation is the thing the source policy blocks.
  `<!-- source-pending: ... -->` instead.
- **Missing the exit option.** A matrix that does not record "what
  would make us switch?" produces a decision that cannot be
  reviewed in 12 months.
- **Confusing RoCEv2 with lossless Ethernet.** RoCEv2 (IBTA Annex
  A17) is the RDMA transport; lossless Ethernet is the PFC/ECN
  configured L2/L3 that carries it. The matrix should note both.
- **Giving each fabric a vague "lock-in" score.** Name the specific
  single points of vendor failure (one silicon vendor, one NOS
  vendor, one subnet manager). Vague lock-in is a non-finding.

## 6. References

### Technology specifications

- InfiniBand Trade Association (IBTA), *InfiniBand Architecture
  Specification*, Volume 1 and Volume 2 — <https://www.infinibandta.org/>
- IBTA, *RoCEv2* (Annex A17 to the InfiniBand Architecture
  Specification; UDP/IP-routable RDMA transport) —
  <https://www.infinibandta.org/>
- IEEE 802.1Qbb — *Priority-based Flow Control (PFC)* —
  <https://1.ieee802.org/dcb/802-1qbb/>
- IEEE 802.1Qaz — *Enhanced Transmission Selection (ETS)* —
  <https://1.ieee802.org/dcb/802-1qaz/>
- IETF RFC 3168 — *The Addition of Explicit Congestion Notification
  (ECN) to IP* — <https://datatracker.ietf.org/doc/html/rfc3168>
- Ultra Ethernet Consortium — project page and specifications
  (UEC 1.0 published 2025) —
  <https://ultraethernet.org/>
  <https://www.linuxfoundation.org/projects/ultra-ethernet-consortium>

### Governance anchors

- NIST AI Risk Management Framework (AI RMF 1.0) — MAP and GOVERN
  functions bear on build-vs-buy decisions as technology supply-chain
  choices — <https://www.nist.gov/itl/ai-risk-management-framework>
- NIST SP 800-161r1, *Cybersecurity Supply Chain Risk Management
  Practices* (the lock-in / vendor-diversity axis) —
  <https://csrc.nist.gov/pubs/sp/800/161/r1/final>
- MITRE ATLAS (supply-chain-adjacent AI-system threats) —
  <https://atlas.mitre.org/>

### Open-NOS references

- SONiC community — <https://sonicfoundation.dev/>

<!-- Source-policy note: UEC conformance lists, specific public UEC
deployment sizes, and current per-vendor SKU specifics are areas
where the source policy forbids invention. Those cells are marked
`<!-- source-pending: ... -->` until a reviewer confirms them against
primary sources (UEC member list, vendor datasheets, operator
conference talks). IBTA and IEEE specifications are stable primary
sources and are cited by number. NIST AI RMF and SP 800-161r1 are
used only as governance anchors for the lock-in and supply-chain
dimensions; they are not asserted to make a build-vs-buy choice on
behalf of the programme. -->
