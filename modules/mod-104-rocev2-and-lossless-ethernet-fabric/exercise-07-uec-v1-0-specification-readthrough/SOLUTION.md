# exercise-07: UEC v1.0 Specification Read-through — Solution

## 1. Solution overview

This is a specification-read exercise. The learner reads the Ultra
Ethernet Consortium (UEC) v1.0 specification and produces a structured
read that a practitioner can use to (a) understand what UEC changes
vs. classical RoCEv2 and (b) decide what parts of the specification
are already relevant to current designs and what parts are forward-
looking.

The grader is checking that the learner can:

- State UEC's **motivation** in terms of the limitations of classical
  RoCEv2 (not as marketing).
- Identify UEC's **layered architecture** (physical, link, network,
  transport, software) and the key innovation at each layer.
- Trace a single UEC request end-to-end (analogous to exercise-01 but
  with UEC semantics) and point at exactly which RoCEv2 constraints
  it removes.
- Separate what is in **v1.0 as a hard requirement** from what the
  spec marks as optional / implementation-defined.

Because the UEC specification is large and evolving, the student
should flag anything they cannot verify against a dated section as a
research gap for a later confirmation pass.

## 2. Worked answer / Implementation

### 2.1 Why UEC (motivation, in one page)

Classical RoCEv2 was designed for Infiniband-shaped environments and
inherits several constraints that are increasingly painful at
AI-training scale:

1. **Per-QP single-path pinning.** Because the UDP source port is
   fixed per QP, ECMP cannot spread a single QP across the spine.
   AI collective traffic is dominated by a small number of fat flows,
   so classical RoCE routinely under-utilises the spine while hot-
   spotting one path.
2. **In-order delivery requirement of RC.** Any reordering triggers
   go-back-N recovery, so packet spraying is incompatible with RC.
3. **DCQCN is a coarse signal.** CNPs react per-flow after the fact;
   richer, in-band telemetry would react faster and more precisely.
4. **PFC is a correctness-critical backstop with real failure modes.**
   PFC pause propagation, head-of-line blocking, and deadlock
   scenarios are well documented (see exercise-05's Microsoft
   references).
5. **Multi-tenant and security primitives are weak.** RoCE was not
   designed for tenant isolation; EVPN-VXLAN is an overlay patch, not
   a native transport feature (see exercise-06).

UEC v1.0 is the industry's consortium-driven answer to those pain
points, with the explicit goal of running AI/HPC workloads at
hyperscale over Ethernet with end-to-end optimisations and open,
interoperable semantics.

### 2.2 UEC layered architecture (headline items per layer)

UEC v1.0 defines improvements across the Ethernet stack. The headline
items per layer:

| Layer | Headline items |
|---|---|
| **Physical** | High-speed Ethernet (400/800 GbE and beyond); improved FEC profile tuned for AI workloads; link quality measurement primitives. |
| **Link** | Optional link-level retransmission ("LLR") so that transient errors do not propagate to the transport layer; improved DCB primitives (PFC refinements, credit-based options). |
| **Network** | Packet-level / flowlet-level **multipath** (packet spraying) with in-network support; flexible hashing; in-band telemetry hooks. |
| **Transport — Ultra Ethernet Transport (UET)** | The core innovation. Supports **out-of-order delivery**, **selective retransmission**, modern CC (receiver-driven and sender-driven variants), ephemeral connections, and application-visible delivery semantics appropriate for AI workloads. |
| **Software / API** | `libfabric`-based API with UEC provider; interop with existing RDMA verbs programming models where practical. |
| **Security** | In-transport encryption and authentication hooks, designed in from v1.0 rather than bolted on. |

(Exact UEC v1.0 section numbering and titles for "LLR", "UET", and
the API profile names should be confirmed against the dated released
specification before quoting; the spec has evolved across draft and
release milestones.)

### 2.3 How UEC removes specific RoCEv2 pain points

| RoCEv2 pain point | UEC v1.0 answer |
|---|---|
| Single-QP single-path pinning | Multipath / packet spraying at the network layer. One UEC flow intentionally spreads across many fabric paths. |
| RC requires in-order delivery | UET is defined around **out-of-order delivery** with selective retransmission. The transport does not require packets to arrive in order. |
| DCQCN coarse CC signal | UEC CC profile (richer in-band signals; telemetry-driven). |
| PFC as correctness-critical backstop | PFC remains available but UEC reduces reliance on it by making transport more loss-tolerant and by supporting optional link-level retransmission. |
| Weak multi-tenant / security | Native transport-level security; tenant-aware connection semantics. |
| API locked to IB verbs | `libfabric`-based API, provider for UEC. |

### 2.4 A UET request end-to-end (analogous to exercise-01)

At a conceptual level:

1. The application posts a request through the `libfabric` UEC
   provider (not `ibv_post_send`). The request identifies source and
   destination endpoints and the memory regions.
2. The NIC fragments the request into UET packets. Each packet
   carries a UET header with a per-packet sequence number, a message
   identifier, and the information needed for selective
   retransmission and out-of-order reassembly.
3. The network sprays the packets across multiple fabric paths.
   In-network entropy is explicit (not a side effect of UDP source
   port hashing).
4. Switches apply congestion signalling (ECN-like + richer in-band
   metadata) when queues build. UEC CC reacts per packet, not per
   RTT-worth of CNPs.
5. The receiver reassembles the message in any order, uses selective
   retransmission requests to recover any missing packets, and signals
   completion to the application.
6. Completion is at the message level, not at the per-packet IB
   level.

The learner's answer should contrast this with the exercise-01 walk
and name exactly which step removes which RoCEv2 constraint.

### 2.5 What is mandatory vs. optional in v1.0

The specification distinguishes **mandatory** features (an
"interoperable UEC v1.0 implementation" must support them) from
**optional** / **implementation-defined** features. The learner must
produce a short catalog of each, with section references.

(This section should be populated with concrete MUST / MAY / SHOULD
items by section number against the released UEC v1.0 specification;
without the dated PDF in hand, specific MUSTs should not be quoted.)

Practitioner notes that *are* safe to state without quoting:

- UEC is explicit about running over standard Ethernet physical
  media; it is not a parallel wire format.
- UEC coexists with RoCEv2 on the same fabric (hardware can support
  both); migrations are expected to be gradual.
- UEC's expected v1 adopters are consortium members with first-
  generation UEC-capable NICs and switches; interop with existing
  RoCE deployments is a near-term constraint.

### 2.6 Practitioner take-aways

1. **If you are designing a fabric in 2026 for a 2028+ deployment,
   UEC-capable silicon should be on your RFP checklist**, even if
   initial production traffic will still be RoCEv2.
2. **The hardest part of a RoCE-to-UEC migration will be the
   application layer** (verbs → libfabric; in-order → out-of-order
   semantics), not the switch. Start pathfinding early.
3. **UEC does not retire PFC overnight.** PFC remains in the toolbox
   as a last-resort backstop; the discipline from exercise-02 is
   still relevant.
4. **Packet spraying forces a rethink of telemetry.** Per-flow
   measurement does not mean the same thing when a flow is
   intentionally multi-path. Plan telemetry at the message and
   per-packet level, not at the flow level.
5. **UEC closes the Infiniband gap on packet spraying and out-of-
   order delivery** — features Infiniband has had for years. Expect
   the vendor conversation to shift from "RoCE vs. IB" to "UEC vs.
   IB" over the 2026–2028 window.

## 3. Validation steps

1. Open the dated UEC v1.0 specification and confirm each headline
   item in section 2.2 is present with a section reference. Replace
   generic names (LLR, UET) with the spec's actual terms if they
   differ.
2. Where the read-through cites a MUST / SHOULD / MAY, record the
   section number alongside it.
3. Cross-check against the exercise-01 walk: for each of the five
   RoCEv2 pain points listed in 2.1, confirm the UEC answer in 2.3
   is actually in the specification.
4. Where consortium marketing material and the specification differ
   (marketing tends to overstate), trust the specification.
5. For each research-gap note in the read-through, capture what a
   confirmation looks like (section number, page) so the gap closes
   deterministically.

## 4. Rubric / review checklist

- [ ] Motivation (2.1) is framed in terms of concrete RoCEv2
      limitations, not generic AI-fabric sloganry.
- [ ] Layered architecture is listed with headline items per layer.
- [ ] A side-by-side "RoCEv2 pain → UEC answer" table is included.
- [ ] A conceptual UET end-to-end walk is provided and contrasts
      explicitly with the exercise-01 RoCEv2 walk.
- [ ] Mandatory vs. optional features are at least listed as a
      section to populate from the dated spec (with explicit
      research-gap notes if specific sections are not quoted).
- [ ] Practitioner take-aways include at least one imperative
      ("do X") and at least one risk or caveat ("do not assume Y").
- [ ] Any specific technical claim is either sourced to the UEC
      specification or flagged as a research gap for a later pass.
- [ ] The read-through does **not** claim UEC retires PFC, DCQCN, or
      the operational discipline from exercises 2, 4, 5, and 6.
- [ ] The read-through acknowledges the migration cost at the
      application layer, not just the fabric.

## 5. Common mistakes

- Treating UEC as a successor to RoCEv2 that is backward-compatible
  by default. Transport-level compatibility is not free — the
  application programming model changes.
- Confusing UEC with Infiniband. UEC is an Ethernet-layered
  specification that imports IB-class features; the physical media
  and ecosystem are Ethernet's.
- Overselling UEC CC as replacing all prior CC work. In practice UEC
  CC profiles coexist with (and build on) prior ideas (DCQCN, HPCC,
  TIMELY).
- Omitting the migration cost at the libfabric / application layer.
- Quoting feature names from pre-v1.0 drafts; the names shifted
  across drafts and v1.0 is the authoritative baseline.
- Confidently quoting section numbers without the dated PDF in hand.

## 6. References

- Ultra Ethernet Consortium, *UEC Specification v1.0*:
  https://ultraethernet.org/ (member-access specification; refer to
  the current release page for versioning).
- Ultra Ethernet Consortium, *White Paper: Overview and Motivation*
  (public): https://ultraethernet.org/wp-content/uploads/sites/20/
  (link current UEC public white paper here).
  (The exact current white-paper URL and revision date should be
  pulled from the UEC public site before this reference is quoted
  externally.)
- OpenFabrics Alliance, *libfabric* home and provider documentation:
  https://ofiwg.github.io/libfabric/
- IBTA *InfiniBand Architecture Specification, Volume 1, Annex A17*
  (RoCEv2, for contrast):
  https://www.infinibandta.org/ibta-specification/
- Zhu, Y. et al., *Congestion Control for Large-Scale RDMA
  Deployments* (DCQCN), SIGCOMM 2015 (context).
- Li, Y. et al., *HPCC: High Precision Congestion Control*, SIGCOMM
  2019 (context).
