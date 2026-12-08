# exercise-05: Meta and Microsoft Case Study Extract — Solution

## 1. Solution overview

This is a research / synthesis exercise. The learner reads what Meta
and Microsoft have published about their AI RoCE fabrics and extracts
the *decisions* and *trade-offs* that a practitioner can apply — not
just the headlines.

The grader expects the write-up to be grounded in cited public
material (engineering blogs, SIGCOMM / NSDI papers, OCP talks) and to
distinguish clearly between:

- **Stated facts** from the source material (what the authors said
  they did).
- **Inferences** the learner draws.
- **Gaps** where the public material is silent or has evolved and the
  learner has flagged as a research gap for a later confirmation pass.

Two canonical bodies of material to work from:

1. **Microsoft** — the DCQCN origin paper and its follow-ups, and the
   HPN/Ciena-era production-deployment papers. These are foundational
   for anyone running RoCE at scale.
2. **Meta** — the "Building Meta's GenAI Infrastructure" engineering
   blog and the AI/HPC-fabric Networking@Scale talks, which disclose
   Meta's split-fabric (RoCE back-end + separate front-end) design
   for GenAI training clusters.

## 2. Worked answer / Implementation

### 2.1 Microsoft — decisions extracted

#### Decision M-1: RoCEv2 over a routed fabric, not Ethernet-flat.

Microsoft chose RoCEv2 specifically because the fabric must route
(no spanning-tree, no single L2 broadcast domain). UDP port 4791 gives
them ECMP entropy and IP-level diagnosability.

- **Trade-off:** more complex host-side config (DSCP, cma_roce_mode)
  in exchange for operational sanity at scale.
- **Source:** DCQCN paper, *Congestion Control for Large-Scale RDMA
  Deployments*, Zhu et al., SIGCOMM 2015.

#### Decision M-2: ECN as the primary congestion signal; PFC as the backstop.

The DCQCN paper is explicit that running RoCE at scale on PFC alone
produces head-of-line blocking, "pause propagation" / "victim flows",
and periodic fabric-wide stalls. The fix is an ECN-marking +
CNP-reaction loop that reacts *before* PFC pauses.

- **Trade-off:** more moving parts (WRED thresholds, CNP generation,
  Rp/Np timers) but a system that actually works at 10 000-GPU scale.
- **Source:** DCQCN paper, SIGCOMM 2015; Microsoft's subsequent
  tuning write-ups and documentation.

#### Decision M-3: Deadlock- and storm-protection as first-class concerns.

Microsoft's operational papers emphasise that at hyperscale the risk
is not an individual mis-tuned link; it is a *rare correlated event*
(firmware bug, buggy NIC, mis-cabling) that creates a PFC-induced
deadlock cycle. PFC watchdogs, loop breakers, and explicit anti-
deadlock routing become mandatory, not optional.

- **Trade-off:** false positives (watchdog fires and drops a healthy
  queue) accepted in exchange for bounded blast radius.
- **Source:** "RDMA over Commodity Ethernet at Scale" (ACM CoNEXT /
  SIGCOMM-era paper on Microsoft's production deployment), and
  follow-up Microsoft Research posts. (The precise paper title/year
  and preferred citation should be confirmed against Microsoft's
  current research portal before this is quoted externally.)

#### Decision M-4: HPCC-style per-packet feedback is a logical successor to DCQCN.

Microsoft (with Alibaba and others) co-published HPCC, a congestion
scheme that uses In-band Network Telemetry (INT) for per-packet
precise feedback. This is widely read as the direction of travel: ECN
marks are too coarse at AI-fabric scale.

- **Source:** HPCC paper, *High Precision Congestion Control*, Li et
  al., SIGCOMM 2019.

### 2.2 Meta — decisions extracted

#### Decision Me-1: Split fabrics — back-end RoCE, separate front-end.

Meta's GenAI infrastructure blog (and subsequent Networking@Scale
talks) describes an explicit split between a **back-end training
fabric** (RoCE, lossless, one priority) and a **front-end fabric**
carrying storage, management, and inference serving.

- **Trade-off:** more hardware (two fabrics) in exchange for isolating
  the training fabric from any best-effort or bursty traffic that
  would upset the lossless priority.
- **Source:** Meta Engineering, *Building Meta's GenAI
  Infrastructure* (engineering.fb.com, 2024).

#### Decision Me-2: Rail-optimised topology, not a flat Clos.

Meta's disclosed design is rail-optimised: the N-th GPU of every node
connects to the same "rail" leaf, so an all-reduce ring stays on a
rail, minimising cross-rail traffic and bounding the hash-collision
blast radius.

- **Trade-off:** more intricate wiring and more rail leaves vs. a
  single flat Clos, in exchange for deterministic collective
  performance.
- **Source:** Meta Networking@Scale / OCP talks on AI training fabric
  topology. (Cite the specific talk/paper title and year from the
  current engineering.fb.com archive before this appears in a
  production document.)

#### Decision Me-3: Standardise on RoCEv2 plus adaptive routing / packet-level load balancing.

Meta's disclosures state that a single-flow, single-QP RoCE flow is
not enough to saturate the uplinks of a modern leaf, which drives
them toward adaptive-routing-capable silicon (or packet spraying via
UEC-style transports).

- **Trade-off:** requires NIC/DPU co-operation (out-of-order delivery
  tolerance) or vendor-specific adaptive routing on the switch.
- **Source:** Meta Networking@Scale talks; aligned with the UEC
  motivation covered in exercise-07.

#### Decision Me-4: Operational discipline — firmware pinning, telemetry, drain/upgrade routine.

Meta discloses heavy investment in fabric telemetry, firmware pinning
across the NIC/DPU/switch stack, and well-rehearsed drain-and-upgrade
procedures. The pattern is "the fabric is a product with a release
train", not "a collection of switches with a config file".

- **Source:** Meta Engineering posts on fleet and firmware management
  for AI infrastructure. (Cite the specific posts from the current
  engineering.fb.com archive before this appears externally.)

### 2.3 Side-by-side comparison

| Dimension | Microsoft (public literature) | Meta (public literature) |
|---|---|---|
| Fabric layer | RoCEv2 over routed Ethernet | RoCEv2 over routed Ethernet (back-end) + separate front-end |
| CC algorithm | DCQCN (origin); HPCC direction | DCQCN; publicly interested in packet-spraying transports |
| Primary CC signal | ECN (CNP reaction) | ECN; moving toward richer signals |
| PFC role | Backstop only; watchdogs mandatory | Backstop only; watchdogs mandatory |
| Topology | Clos; rail-affinity noted in follow-ups | Rail-optimised 2-tier Clos, disclosed by name |
| Scale | Public-cloud scale, multi-tenant | Single-tenant GenAI training clusters, large single-job scale |
| Direction of travel | HPCC / precise CC | UEC and packet spraying for multi-path RoCE |

### 2.4 Practitioner take-aways

1. **If you are building a RoCE fabric in 2026, you are building
   Microsoft's DCQCN design plus Meta's rail-optimised topology
   plus whatever your silicon vendor's packet-spraying story is.**
   None of the three came out of the box; they are the result of a
   decade of public post-mortems.
2. **ECN first, PFC backstop, watchdog mandatory.** This is not
   optional and both companies have independently arrived at it.
3. **Rail-optimised wiring is a first-order correctness decision**,
   not an optimisation.
4. **Treat the fabric like a product with a release train.** Pin
   firmware, test combinations, don't ad-hoc upgrade.
5. **Plan for a successor transport.** Both companies' public writing
   suggests the UEC / packet-spraying direction is not optional
   long-term (see exercise-07).

## 3. Validation steps

1. Open each cited source and confirm the decision attributed to it is
   actually present in the text. A good extract survives this check
   literally.
2. Note the *date* on each source; a 2015 paper describes a 2015
   design. Flag anything older than ~3 years as "worth cross-checking
   against newer disclosures".
3. For each decision in the write-up, ask: "Could I justify this
   choice to a VP without referencing the trade-off column?" If no,
   the extract is a news summary, not an engineering extract.
4. For each research-gap note in the write-up, record what a
   confirmation would look like (paper title, URL) so the gap closes
   deterministically later.

## 4. Rubric / review checklist

- [ ] Each extracted decision is attributed to a specific, cited
      source (paper, blog post, or talk title with year).
- [ ] Each decision has an explicit trade-off column, not just a
      description.
- [ ] A side-by-side comparison of the two companies is included and
      the differences (e.g. split fabric at Meta, cloud-tenancy
      concerns at Microsoft) are not glossed over.
- [ ] At least one direction-of-travel signal (HPCC, UEC) is
      identified and linked to the newer modules (exercise-07).
- [ ] At least one practitioner take-away is written in imperative
      form ("do X, not Y"), not as generic observation.
- [ ] Any unverifiable specific (precise cluster sizes, benchmark
      numbers, un-named customers) is either cited or flagged as a
      research gap for a later confirmation pass.
- [ ] The extract does not invent an incident, outage, or customer
      quote that is not present in the source.

## 5. Common mistakes

- Treating marketing blog claims as paper-grade facts. Engineering
  blogs are useful but omit numbers; be honest about what is sourced.
- Confusing DCQCN (Microsoft Research) with HPCC (joint Alibaba-era
  work). They are related but distinct schemes.
- Confusing Microsoft's hyperscale cloud fabric (multi-tenant) with
  Meta's GenAI training fabric (single-tenant). The design pressures
  are different and so are the trade-offs.
- Over-generalising from Meta's rail-optimised disclosure to "all
  training fabrics should be rail-optimised". The disclosure is
  strong evidence but the learner should state it as a design
  pattern, not as a universal law.
- Inventing specifics. The source policy is explicit: do not invent
  metrics, incidents, or case studies. When in doubt, flag the claim
  as a research gap for a later confirmation pass.

## 6. References

- Zhu, Y. et al., *Congestion Control for Large-Scale RDMA
  Deployments* (DCQCN), SIGCOMM 2015:
  https://dl.acm.org/doi/10.1145/2785956.2787484
- Guo, C. et al., *RDMA over Commodity Ethernet at Scale*, SIGCOMM
  2016: https://dl.acm.org/doi/10.1145/2934872.2934908
- Li, Y. et al., *HPCC: High Precision Congestion Control*, SIGCOMM
  2019: https://dl.acm.org/doi/10.1145/3341302.3342085
- Meta Engineering, *Building Meta's GenAI Infrastructure* (2024):
  https://engineering.fb.com/2024/03/12/data-center-engineering/building-metas-genai-infrastructure/
- Meta OCP / Networking@Scale talks on AI training fabric:
  https://engineering.fb.com/category/networking-traffic/
  (The specific OCP 2024/2025 talk titles and canonical URLs should
  be sourced from the current engineering.fb.com archive before this
  reference is quoted externally.)
- Microsoft HPN papers and engineering blogs:
  https://www.microsoft.com/en-us/research/
  (The most recent Microsoft HPN production disclosure should be
  sourced from the current Microsoft Research portal before this
  reference is quoted externally.)
- IBTA *InfiniBand Architecture Specification, Volume 1, Annex A17
  (RoCEv2)*: https://www.infinibandta.org/ibta-specification/
