# mod-103 / exercise-01 — IBTA Spec Read-through with Engineering Annotations

## 1. Solution overview

This exercise builds the mental model an AI-network engineer needs when they
pick up the IBTA *InfiniBand Architecture Specification* (Volume 1 — Core
Architecture; Volume 2 — Physical Specifications) for the first time. The
deliverable is an **annotated reading guide** that maps each spec section to
the engineering decision it governs in an AI training fabric: which transport
to pick, how the SM programs the fabric, which counters prove the link is
healthy, how QoS and partitioning are expressed on the wire, and where the
spec intentionally leaves room for vendor implementation (and therefore where
NVIDIA / rdma-core docs become the next source of truth).

The read-through is intentionally **spec-first**: learners are expected to
quote section numbers from the IBTA document, not from vendor blog posts.
Vendor docs enter only when the spec defers to implementation (e.g. adaptive
routing in Quantum-2, SHARP aggregation nodes).

Deliverable shape:

1. A one-page roadmap of the two IBTA volumes with per-chapter "what to read
   / what to skim / what to skip" guidance.
2. Twelve to twenty *engineering annotations* (one per key concept) that
   each contain: spec citation, plain-English restatement, failure mode if
   misunderstood, and an observability hook (counter, tool, or verb call).
3. A short "spec vs. reality" note on where the IBTA text underspecifies
   NDR/XDR-era hardware.

## 2. Worked answer / Implementation

### 2.1 Roadmap over the IBTA volumes

IBTA Volume 1 — *Core Architecture* — is the volume AI-network engineers
spend the most time in. The roadmap below is organized by the chapter
groupings that IBTA has maintained across the 1.3–1.7 revisions. Section
numbers should be re-verified against whichever release the learner has on
hand because IBTA re-paginates between revisions.

| Vol | Chapter group | Read / skim / skip | Why it matters for an AI fabric |
|-----|----------------|--------------------|--------------------------------|
| 1 | Architectural Overview | **Read** | Establishes LID, GID, GUID, QP, CQ, PD, MR terminology every verbs call touches. |
| 1 | Link Layer | **Read** | Credit-based flow control, VLs, SL↔VL mapping, MTU negotiation, LLR — directly explains why IB is lossless and how head-of-line blocking is bounded. |
| 1 | Network Layer | **Skim** | Mostly GRH / routing between subnets; AI clusters are usually single-subnet so skim unless you run inter-subnet. |
| 1 | Transport Layer | **Read** | RC vs. UC vs. UD vs. RD semantics; message ordering; QP state machine. RC is the workhorse for RDMA WRITE/READ used by NCCL and friends. |
| 1 | Operations (WR / WC / Verbs) | **Read** | Defines SEND, RDMA WRITE, RDMA READ, ATOMIC, immediate data — maps 1:1 to libibverbs calls. |
| 1 | Management (SMI, GSI, MADs, SA, PM) | **Read** | Subnet Manager interface, Subnet Administration queries, Performance Manager counters. Everything OpenSM / UFM does is in this chapter. |
| 1 | Partitioning, SL, QoS, Congestion | **Read** | PKey semantics, SL/VL arbitration, BECN/FECN, CCT tables. Underpins exercises 05 and 07. |
| 2 | Physical Layer: electrical, cables, signaling | **Skim** | Learn where SDR/DDR/QDR/FDR/EDR/HDR/NDR/XDR signalling rates come from and how auto-negotiation works; deep electrical detail only matters if you debug cables/transceivers. |
| 2 | Link Training / state machine | **Skim–Read** | Needed when triaging LinkDown / LinkErrorRecovery storms. |

### 2.2 Twelve-to-twenty engineering annotations (worked example set)

Each annotation follows the same shape so it is easy to grade and easy to
re-use in runbooks:

> **Concept** — IBTA spec citation (volume, section title) · plain-English
> restatement · failure mode if misunderstood · observability hook.

The examples below are representative; the grading rubric expects the
learner to produce a set of this character, with real section numbers from
the revision they cite.

1. **GUID vs. LID vs. GID.** Vol 1 "Addressing" chapter. GUIDs are
   EUI-64 persistent identifiers burned into the HCA / port; LIDs are
   16-bit subnet-local addresses assigned by the SM; GIDs are 128-bit
   IPv6-formatted identifiers formed from the subnet prefix and the port
   GUID. *Failure mode:* confusing LID and GUID when writing automation —
   LIDs change across sweeps, GUIDs do not; use GUIDs for inventory and
   LIDs only for live routing debug. *Hook:* `ibstat`, `ibnetdiscover`,
   `saquery PortInfoRecord`.

2. **Queue Pair state machine.** Vol 1 "Transport Layer" — state diagram
   RESET → INIT → RTR → RTS → SQD/SQE/ERR. *Failure mode:* an application
   that forgets to transition INIT → RTR → RTS gets "silent" send failures.
   *Hook:* `ibv_query_qp()` state field; libibverbs tracepoints.

3. **RC vs. UD vs. UC vs. RD transports.** Vol 1 "Transport Layer".
   NCCL and nccl-rdma-sharp-plugins use RC for RDMA WRITE over its
   collective rings; UD is used by SM traffic and by IPoIB datagram mode.
   *Failure mode:* assuming RD is available — in practice no modern HCA
   implements RD, so exam/interview answers that lean on it are a smell.

4. **Message vs. segment vs. MTU.** Vol 1 — path MTU is negotiated via
   SA PathRecord; message size is bounded by RC max_message (2³¹ bytes
   per spec). *Failure mode:* assuming the HCA segments arbitrarily; the
   path MTU is what the SM returns via PathRecord. *Hook:*
   `saquery PathRecord`, `ibv_query_port` `active_mtu`.

5. **Credit-based flow control & virtual lanes.** Vol 1 "Link Layer".
   Each VL gets an independent credit pool, making IB lossless **per VL**.
   *Failure mode:* conflating SL (service level) with VL (virtual lane) —
   SL is an endpoint-visible tag, VL is the link-level resource; the
   SL-to-VL table in each switch maps one to the other. *Hook:*
   `smpquery SL2VL`, `PortXmitWaitExt` (indicates credit starvation).

6. **PKey (partition) semantics.** Vol 1 "Partitioning". Membership
   high-order bit = 1 ⇒ *full member*; = 0 ⇒ *limited member*.
   Limited↔limited communication is forbidden by the SM; limited↔full
   is allowed. Default PKey 0xFFFF is the "all-ports-full" partition.
   *Failure mode:* writing a partitions.conf that silently renders the
   default partition limited. *Hook:* `smpartquery`, `saquery -P`.

7. **MADs / SMPs / GMPs.** Vol 1 "Management". Subnet Management
   Packets travel on QP0/VL15; General Management Packets travel on QP1.
   VL15 is non-flow-controlled and is reserved for management traffic.
   *Failure mode:* saturating VL15 by misusing GMPs — e.g. misconfigured
   performance polling. *Hook:* `VL15Dropped` counter.

8. **Subnet Administration queries.** Vol 1 "SA". SA is the queryable
   database that the SM exposes — PathRecord, MCMemberRecord, NodeInfo,
   LinkRecord, PortInfoRecord etc. *Hook:* `saquery`, `ibsim`.

9. **Performance Manager counters.** Vol 1 "PM". Basic PortCounters
   are 32-bit and saturate under NDR; `PortCountersExtended` is 64-bit
   and must be used for long-lived telemetry. *Failure mode:* using
   `PortRcvData` on a 400 Gb/s port and getting an apparently-regressing
   counter because of wraparound. *Hook:* `perfquery -x`.

10. **Service Level / QoS.** Vol 1 "QoS". SL is an endpoint tag; the
    SM programs `SL2VLMappingTable`s in switches and an arbitration
    table (`VLArbitrationTable`) that gives weight to high-priority /
    low-priority VLs. *Failure mode:* assuming SL alone creates QoS —
    the SM must also program VL mappings and arbitration weights.

11. **Congestion control (CCA).** Vol 1 "Congestion Control".
    Switches set the BECN bit on congested packets; the destination
    echoes an FECN-style notification back to the source; the source
    reduces its injection rate per the Congestion Control Table (CCT).
    *Failure mode:* assuming IB CCA is on by default — on NDR fabrics
    adaptive routing + CCA are both configurable; test under load.

12. **Multicast.** Vol 1 "Multicast". MLID allocation is centralized
    at the SM; MCMemberRecord joins/leaves. IPoIB uses multicast heavily
    for ARP/ND; AI collectives rarely use IB multicast directly because
    NCCL prefers RDMA WRITE over an RC ring (and SHARP for in-network
    reduction). *Hook:* `saquery MCMemberRecord`.

13. **LinkInfo / LinkWidth / LinkSpeed.** Vol 1 + Vol 2. Reports
    active vs. enabled width (1x/4x) and speed (SDR..NDR..XDR). Port
    that negotiates down (e.g. 4x enabled but 1x active) usually means
    bad cable or seating. *Hook:* `iblinkinfo`, `ibstatus`.

14. **Link training state machine.** Vol 2. States Polling, Training,
    LinkUp, LinkError. *Hook:* Mellanox `mlxlink` for PHY telemetry; IB
    spec counters `LinkErrorRecoveryCounter`, `LinkDownedCounter`.

15. **MTU and HeadroomBuffer.** Vol 1 link layer. HCA port advertises
    `NeighborMTU`; actual MTU on a given path is min across the path.
    *Failure mode:* assuming 4 KiB MTU end-to-end when one switch port
    has `NeighborMTU=2048`. *Hook:* `smpquery PortInfo`.

16. **Service Record / CM.** Vol 1 "CM". RC connection setup — REQ,
    REP, RTU. Underlies librdmacm connection negotiation.

17. **Atomics.** Vol 1 "Transport". CompareAndSwap and FetchAndAdd
    are 64-bit atomics guaranteed per spec; implementations may offer
    extended atomics (vendor-specific). *Hook:* `ibv_query_device` for
    `atomic_cap`.

18. **Immediate data / IMMDT.** Vol 1 "Transport". RDMA WRITE WITH
    IMM delivers a 32-bit immediate into the receiver's completion
    queue; used by NCCL's send path for signaling.

Learners who produce ~12 of this quality pass; ~18 earn an "excellent"
grade. Section numbers must be real citations from the IBTA volume the
learner is reading — the exercise explicitly rejects annotations that
quote only vendor blog posts.

### 2.3 Where IBTA under-specifies NDR / XDR reality

Record these as the final section of the annotated read-through:

- **Adaptive routing & packet reordering.** IBTA defines order-preserving
  RC semantics on a single path. Quantum-2 and later switches may route
  packets of the same flow across multiple paths (adaptive routing) and
  rely on HCA reorder buffers to preserve RC ordering; this behavior is
  vendor-specific. Point learners at NVIDIA's adaptive-routing
  documentation.
- **SHARP aggregation nodes.** The IBTA spec defines the transport but
  not in-network reduction. SHARP is a NVIDIA/Mellanox protocol layered
  on top of IB; exercise 04 covers it.
- **Quantum-2 "SHARPv2" streaming aggregation**, DPU offload, GPUDirect
  RDMA — all outside IBTA.
- **NDR/XDR electrical details** (PAM4 signalling, FEC) were introduced
  in later IBTA volume-2 revisions. XDR (800 Gb/s class) normative text
  appeared in the IBTA 1.7 series; because IBTA re-paginates and re-
  revises between releases, learners are expected to cite the revision
  number printed on the title page of the volume they actually read
  rather than copying "1.7" verbatim from this guide.

## 3. Validation steps

A reviewer should be able to check, in under 20 minutes:

1. **Citation integrity.** For each annotation, open the cited IBTA
   section and confirm the plain-English restatement matches the
   normative text. Annotations that cite only vendor pages fail this
   step.
2. **Volume coverage.** At least one annotation each from: Link Layer,
   Transport Layer, Management, QoS/Partition, Physical Layer.
3. **Observability hook present.** Every annotation names at least one
   counter / verbs call / userspace tool a working engineer would use.
4. **NDR/XDR gap section exists.** Learner has written the "where IBTA
   stops" paragraph with at least one concrete example (adaptive
   routing, SHARP, or electrical FEC).
5. **No invented numbers.** Spot-check any specific numeric claim
   (e.g. "NDR is 400 Gb/s per lane") against the IBTA revision cited.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|-----------|--------|----------|
| 12+ annotations in the required shape | 25 % | All five shape fields present on each annotation |
| Coverage across 5 required chapter groups | 20 % | Missing even one group drops to partial credit |
| Observability hooks are real tools/counters | 15 % | Each tool invocation is executable on a live fabric |
| "Where IBTA under-specifies" section | 15 % | ≥1 concrete, named vendor extension |
| Citations map to real IBTA sections | 15 % | Random sample of 3 confirmed |
| Prose is engineer-useful, not a transcription | 10 % | Each annotation names a failure mode |

Strict rejection triggers (regardless of score):

- Fabricated section numbers.
- Any counter or verbs call that does not exist.
- Claiming SHARP, adaptive routing, or PAM4 signalling is part of the
  IBTA core spec when it is a vendor extension.

## 5. Common mistakes

- **Treating IBTA Vol 2 as optional.** Skipping physical-layer text
  leaves the learner unable to debug link training failures later.
- **Confusing SL and VL.** By far the most common slip in QoS
  annotations. Insist on the one-sentence distinction: *SL is an
  endpoint-visible tag; VL is the link-level resource; the SM programs
  the SL↔VL table in each switch.*
- **Citing only vendor blog posts.** The exercise is about the spec. A
  vendor citation is only valid when the spec explicitly defers to
  implementation.
- **Over-reading the Reliable Datagram (RD) transport.** RD is
  normative in IBTA but unimplemented in production HCAs; do not
  design a fabric around it.
- **Mixing 32-bit and 64-bit PM counters.** `PortCountersExtended`
  (64-bit) is the only safe basis for telemetry on NDR links.
- **Assuming congestion control is on by default.** Both CCA and
  adaptive routing must be explicitly enabled on NDR fabrics.
- **Forgetting VL15 is non-flow-controlled.** Learners who try to use
  VL15 for high-rate data get drops that look like fabric bugs.

## 6. References

Authoritative for this exercise:

- IBTA, *InfiniBand Architecture Specification*, Volume 1 (Core
  Architecture) and Volume 2 (Physical Specifications) — purchase /
  download index at https://www.infinibandta.org/ibta-specification/.
  The IBTA publishes incremental revisions (the 1.5 / 1.6 / 1.7
  series are the ones in current circulation at the time of writing);
  the exercise requires learners to cite whichever revision they
  actually read in each annotation, not the revision quoted in this
  reference solution.
- IBTA, *RoCE Specifications* (Annex A16, A17) — referenced only for
  contrast with ethernet transport, used again in mod-104.

Supplementary (vendor / open source — labeled as such):

- NVIDIA / Mellanox OFED and NVIDIA ConnectX / Quantum documentation —
  https://docs.nvidia.com/networking/ (for how the spec is realized in
  modern silicon).
- rdma-core project, `libibverbs(3)`, `libibumad(3)` man pages —
  https://github.com/linux-rdma/rdma-core.
- OpenSM documentation under rdma-core / OpenFabrics —
  https://github.com/linux-rdma/opensm (for how the SM chapter is
  implemented in practice).

The work-packet-listed sources (OWASP ML Top 10, MITRE ATLAS, NIST AI
RMF) are not applicable to this exercise and are intentionally not
cited.
