# exercise-05 — SRD / Aquila / UET Comparative Read — SOLUTION

## 1. Solution overview

The exercise is a reading assignment: compare three production or
near-production replacements for commodity RoCEv2 — AWS **SRD** (Scalable
Reliable Datagram), Google **Aquila**, and the Ultra Ethernet Consortium's
**UET** (Ultra Ethernet Transport) — and produce a side-by-side readout
that identifies where they agree, where they disagree, and what the
implications are for a Network Engineer choosing a stack today.

This reference answer gives the comparative table a learner should
produce, plus the "big three" conceptual threads that tie the three
transports together.

## 2. Worked answer or implementation

### 2.1 The three transports — what they are

- **SRD (Scalable Reliable Datagram)** is the transport AWS designed to run
  underneath its Elastic Fabric Adapter (EFA). It's a custom
  Ethernet-based datagram transport implemented on the Nitro NIC that
  provides reliable delivery, multi-path spraying, and out-of-order
  delivery to the application. SRD is **not** RoCEv2 and is not
  interoperable with it; applications reach it via `libfabric` /
  `libibverbs` shims.
- **Aquila** is a Google-published datacenter fabric and transport designed
  for ML/HPC workloads. It uses a custom L2 ("GNet") on a cell-based
  switching core, with a transport (TrEx/1RMA-class) layered on top.
  Aquila's design prioritises ultra-low latency and in-fabric routing
  decisions rather than end-host CC. It is an internal Google system
  (published at NSDI) and is a reference point, not something a non-Google
  operator deploys.
- **UET (Ultra Ethernet Transport)** is the transport layer defined by the
  Ultra Ethernet Consortium (UEC). It is designed as the successor to
  RoCEv2 for AI/HPC workloads on standard Ethernet: multi-path by default,
  selective retransmit, ephemeral connections, modern congestion control.
  The UEC v1.0 specification set is the authoritative reference.

### 2.2 Comparative table

| Dimension | SRD (AWS EFA) | Aquila (Google) | UET (UEC) |
|---|---|---|---|
| Layer | Datagram transport over Ethernet | Transport over custom L2 ("GNet") | Transport over standard Ethernet |
| Reliability | Reliable, hardware ACK / retransmit | Reliable (TrEx-class) | Reliable, selective retransmit |
| Multi-path | Per-packet spraying, many paths | Yes, cell-based core routes | Per-packet or entity-spraying |
| Ordering guarantee to app | **No** — OOO delivery allowed | Varies by service | **No** ordering across paths; app-level ordering if needed |
| Congestion control | Host-side, tuned for spray | Fabric-side (cell scheduling) + host | Per-packet trimming / INT-style CC (see UEC v1.0) |
| Losslessness | Not required (transport tolerates drops) | Lossless fabric design | Not required — "lossy by default" is a design principle |
| PFC required? | No | No (custom L2) | No |
| Interoperable with RoCEv2? | No | No | Adjacent, but new wire format |
| Who operates it | AWS only (public via EFA) | Google only | Any UEC-aligned vendor stack |
| Primary reference | SRD paper (IEEE Micro 2020 / NSDI talks) | Aquila paper (NSDI 2022) | UEC v1.0 specification |

### 2.3 The three unifying themes

The whole point of the exercise is to draw out *what these three agree
on*, because that's the direction standard Ethernet AI fabrics are
heading.

1. **Spray by default, ordering at the endpoint.**
   All three use per-packet or fine-granularity load balancing and move
   ordering/reassembly into the NIC or application. The RoCEv2 assumption
   of per-flow ordering at the wire is dropped.

2. **Lossless is not a design goal.**
   All three abandon the "PFC everywhere, DCQCN keeps PFC from firing"
   model. SRD and UET explicitly tolerate drops; the transport recovers.
   Aquila's custom L2 makes losslessness a different conversation entirely.
   This is the single largest break from the mod-104/105/107 Ethernet
   baseline.

3. **Connection model is lighter.**
   RoCEv2 QPs are heavyweight and pairwise; SRD and UET both move toward
   ephemeral or connectionless semantics so that one process can fan out
   to many endpoints without `O(N)` state. Aquila folds this into a
   different transport (TrEx) but shares the direction.

The three themes are the thing a learner must take away. Everything
else is detail.

### 2.4 Operator implications (what the reader should actually do)

- **If you operate on AWS EC2 with HPC-class instance types:** EFA/SRD
  is the right path for collective traffic. You will *not* operate the
  transport directly; you'll use it via NCCL's EFA plugin or
  `libfabric`. Your operational surface is instance placement,
  placement-group configuration, and NCCL env vars.
- **If you operate a RoCEv2 fabric today:** keep tuning DCQCN
  (`exercise-02`) and your QoS map (`exercise-04`) and treat UET as the
  migration target. The UEC v1.0 spec is the right reading to make
  procurement decisions for the next refresh.
- **Aquila is a reference, not a deployment target.** It informs how
  fabric-integrated routing can work; you cannot buy it.

## 3. Validation steps

The deliverable is a comparative read, not a running system. "Validation"
means the learner can defend each cell of the table.

- [ ] For every cell in §2.2, the learner can name the primary source
      (paper, spec section) that supports the claim.
- [ ] The learner can answer, in one sentence, *why* each transport
      drops the RoCEv2 "lossless with PFC" model — they are not the same
      reason.
- [ ] The learner can state which transport they would use today, on
      which fabric, with one-sentence justification.
- [ ] The learner can identify at least one capability RoCEv2 has that
      UET gives up (e.g., in-order delivery guarantee at the wire) and
      one that UET gains (e.g., native multi-path without OOO breakage).
- [ ] The learner can point at the specific UEC v1.0 section that defines
      the UET congestion-control approach.

<!-- needs-research: once UEC v1.0 section numbers are pinned in the
learning file, update §3 to reference the exact section for UET CC. -->

## 4. Rubric or review checklist

| Dimension | Points | Pass criteria |
|---|---|---|
| Comparative table | 25 | All three transports, rows match or cover the ones in §2.2 |
| Primary citations | 15 | SRD paper, Aquila paper, UEC spec — explicit, not vendor blogs |
| Unifying themes | 20 | Spray-by-default, losslessness-dropped, lighter-connection themes identified |
| RoCEv2 comparison | 15 | Learner identifies at least one RoCEv2 property given up and one gained |
| Operator implications | 15 | Which transport maps to which fabric type the learner operates |
| Honest about scope | 10 | Aquila flagged as a reference-only system, not a deployment |

## 5. Common mistakes

- **Describing SRD as "RoCEv2 with spraying."** It is not. The wire
  format and connection semantics differ.
- **Treating Aquila as a product.** It is Google-internal. Learners who
  propose to "deploy Aquila" should be corrected.
- **Claiming UET replaces RoCEv2 today.** UET is a spec track; shipping
  UET-capable silicon and software stacks is a near-term but not
  completed migration. Current RoCEv2 fabrics are not obsolete.
- **Forgetting that all three drop the lossless assumption.** This is
  the core architectural pivot and a learner missing it has missed the
  exercise.
- **Citing vendor blog posts as primary sources** for any of the three.
  Each has a canonical paper or spec.
- **Conflating EFA with SRD.** EFA is the NIC + API; SRD is the
  transport. The learner's write-up should distinguish them.

## 6. References

Primary sources:

- SRD: L. Shalev et al., "A Cloud-Optimized Transport Protocol for
  Elastic and Scalable HPC," IEEE Micro, vol. 40, no. 6, Nov./Dec. 2020
  (the SRD paper). AWS also has reInvent talks that elaborate operational
  behaviour.
- Aquila: D. Gibson et al., "Aquila: A unified, low-latency fabric for
  datacenter networks," USENIX NSDI 2022.
- UET: Ultra Ethernet Consortium, UET specification v1.0. See
  https://ultraethernet.org/ for public summaries and member-access
  specification bundles.

Supporting:

- RFC 9330 — Low Latency, Low Loss, and Scalable Throughput (L4S)
  Architecture — context for lossy-by-default transports.
- `exercise-01` — background on the broader CC family these transports
  sit alongside.
- `exercise-03` — adaptive routing / packet spraying drill; SRD and UET
  are the "native spraying transport" cases.
- AWS EFA / NCCL EFA plugin operational documentation
  (https://docs.aws.amazon.com/). Operational reference, not cited for
  the comparative claims.

Work-packet governance sources (listed for completeness, not cited for
any transport claim):

- OWASP Machine Learning Security Top 10 — https://owasp.org/www-project-machine-learning-security-top-10/
- MITRE ATLAS — https://atlas.mitre.org/
- NIST AI RMF — https://www.nist.gov/itl/ai-risk-management-framework
