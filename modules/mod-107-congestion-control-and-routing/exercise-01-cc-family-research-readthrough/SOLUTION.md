# exercise-01 — Congestion-Control Family Research Readthrough — SOLUTION

## 1. Solution overview

The exercise asks the learner to read the primary research literature for the
congestion-control (CC) algorithms that matter on AI fabrics and produce a
one-page readthrough that an on-call engineer could use to pick the right CC
family for a given fabric/workload combination. This reference answer organises
the field by **control signal** (ECN, RTT, in-network telemetry) and
**reaction point** (end-host NIC vs. switch vs. both), then gives a selection
matrix keyed to the three fabric types a Network Engineer in this track will
actually operate:

1. RoCEv2 / lossless Ethernet
2. InfiniBand
3. Ultra Ethernet / EFA-class transports

The deliverable is deliberately a **readthrough** — comprehension and trade-off
reasoning, not a tuning run. Tuning is exercised in `exercise-02`.

## 2. Worked answer or implementation

### 2.1 Taxonomy — group by control signal first

| Family | Signal | Reactor | Switch support required | Target fabrics |
|---|---|---|---|---|
| DCTCP | ECN (single-bit marking, fraction) | End-host TCP | RED/WRED + ECN | Lossy Ethernet, host TCP |
| DCQCN | ECN (per-flow CNP from receiver) + PFC | NIC (rate-based RP/NP state machine) | RED/WRED + ECN + PFC | RoCEv2 |
| TIMELY | RTT gradient | NIC / transport | None (switches opaque) | RDMA on Clos |
| Swift | RTT (fabric + end-host decomposition) | End-host transport | None | Lossy Ethernet (Google-style) |
| HPCC | In-band network telemetry (per-hop queue, link rate) | NIC | INT-capable ASICs | RoCEv2 / next-gen Ethernet |
| PowerTCP | INT (power = queue × bandwidth) | NIC | INT-capable ASICs | RoCEv2 / next-gen Ethernet |
| BBR / CUBIC | Bandwidth probe / loss-based | End-host TCP | None | Kernel TCP (not RDMA) |
| InfiniBand CC (BECN/FECN) | ECN-equivalent (2-bit in BTH) | HCA (IB CC table) | Subnet manager + SL/VL | InfiniBand |

Sources for each row (primary papers / standards) are listed in §6.

### 2.2 Per-family readthrough notes

**DCTCP (Alizadeh et al., SIGCOMM 2010)** — the ancestor of all ECN-marking CC
in datacenters. Switches mark on an instantaneous queue threshold; the host
estimates the marking fraction `α` and cuts `cwnd` proportional to `α/2`. Key
insight learners must take away: DCTCP decouples *throughput* (set by the
threshold) from *latency* (small queues) in a way RED alone cannot. DCTCP is
*not* used directly on RDMA fabrics but its marking model is the parent of
DCQCN.

**DCQCN (Zhu et al., SIGCOMM 2015)** — the de-facto RoCEv2 CC on
Mellanox/NVIDIA ConnectX. Three roles: switch marks ECN on queue; receiver NIC
("notification point", NP) sends CNPs back for marked packets; sender NIC
("reaction point", RP) runs a rate-based AIMD state machine (fast recovery,
active increase, hyper-active increase, timer-based alpha update). DCQCN is
deployed **with** PFC — PFC prevents drops during the RP reaction delay; DCQCN
is what keeps PFC from firing continuously. Learners must understand this
*symbiosis*, not treat PFC as optional.

**TIMELY (Mittal et al., SIGCOMM 2015)** — RTT-gradient control from the host;
switches are opaque. Adjusts rate based on `dRTT/dt`. Works where INT or ECN
are unavailable (e.g., merchant silicon without strict ECN marking). Weaker
than DCQCN on heavily multiplexed incast because RTT is a late, noisy signal.

**Swift (Kumar et al., SIGCOMM 2020)** — Google's generalisation of TIMELY.
Splits target delay into a *fabric* delay and an *end-host* delay, so an
overloaded NIC/CPU doesn't trip fabric-level backoff. Important model even if
you don't deploy Swift directly — it motivates per-host telemetry in modern
fabrics.

**HPCC (Li et al., SIGCOMM 2019)** — Alibaba's in-band telemetry CC. Each
packet carries per-hop link utilisation, queue depth, and tx bytes; sender
computes target window from the bottleneck hop in a single RTT. HPCC
converges one or more orders of magnitude faster than ECN schemes (per the
paper) because no feedback averaging is needed. Requires INT (or
equivalent) on every hop.

<!-- needs-research: cite the precise HPCC vs. DCQCN convergence ratio from the SIGCOMM 2019 paper if the learning file requires a quantitative claim -->

**PowerTCP (Addanki et al., NSDI 2022)** — INT-based like HPCC but uses
*power* = queue × bandwidth as the control variable, which smooths the
oscillation INT schemes can suffer under burst. Treat as an incremental
refinement of HPCC rather than a different family.

**BBR / CUBIC** — kernel TCP, mentioned for completeness. Irrelevant for
RDMA AI traffic; may still be relevant for storage-class or control-plane
TCP over the same fabric.

**InfiniBand CC** — standardised in the IBTA spec (BECN/FECN bits in the Base
Transport Header, CC Table at the HCA, SM-distributed parameters). Conceptually
closer to DCQCN than TIMELY: switch marks, HCA reacts with a rate-based state
machine. Different CC table shape, no PFC analogue (IB uses credit-based
link-level flow control instead of PFC).

### 2.3 Selection matrix (the thing an on-call engineer actually wants)

| Workload / fabric | Primary CC | Why | Backup if unavailable |
|---|---|---|---|
| RoCEv2 AI training, merchant silicon | **DCQCN + PFC** | Vendor-standard; well-exercised with ConnectX NICs | TIMELY (if ECN marking unreliable) |
| RoCEv2 AI training, Spectrum-X or UEC-track hardware | **DCQCN today**; migrate to **UET CC** as hardware/firmware land | UET-style multi-path + selective retransmit removes need for strict PFC | — |
| InfiniBand AI training | **IB CC (BECN/FECN)** with SM-tuned thresholds | Part of the IBTA stack; no alternative on IB | Disable AR + rely on credit flow control only |
| Mixed storage/RDMA Ethernet pod | **DCQCN** for RDMA class, **DCTCP or BBR** for TCP class | Separate traffic classes; see `exercise-04` | — |
| Cross-DC training with INT-capable ASICs | **HPCC / PowerTCP** | INT gives sub-RTT convergence that ECN averaging can't | DCQCN |

### 2.4 How to produce this deliverable for grading

The learner's submission should be a single markdown page containing:

1. The taxonomy table (§2.1).
2. Three to five sentence summaries per family covering: control signal,
   reactor, switch requirement, dominant failure mode.
3. The selection matrix (§2.3) with the learner's own fabric in a row.
4. A citation line per family pointing at the primary reference.

## 3. Validation steps

A learner's submission is "complete" if all of the below are true:

- [ ] Every family in §2.1 appears in the submission with correct control
      signal and reactor.
- [ ] DCQCN is explicitly linked to PFC (one implies the other on RoCEv2);
      a submission that treats them as independent is wrong.
- [ ] The InfiniBand CC entry does **not** reference PFC (IB uses
      credit-based flow control).
- [ ] TIMELY/Swift are correctly identified as RTT-based with no switch
      requirement.
- [ ] HPCC and PowerTCP are correctly identified as needing INT-capable
      switches.
- [ ] The selection matrix cites the learner's own target fabric from the
      curriculum (RoCEv2 and InfiniBand at minimum).

To self-check, the learner can take any one of the following "pop-quiz"
questions and confirm they can answer from their one-pager alone:

- *"We're seeing PFC storms on an 800G RoCEv2 pod with ConnectX-7. Is the
  CC algorithm the right thing to blame first?"* — Correct answer: look at
  DCQCN's reaction (RP state machine) and switch marking thresholds first;
  PFC is the symptom.
- *"We don't have INT support in our switches. Can we run HPCC?"* — No.
  Fall back to DCQCN or TIMELY.
- *"Is BBR safe to turn on for the RDMA traffic class?"* — No, BBR is TCP;
  RDMA has no TCP on-wire.

## 4. Rubric or review checklist

| Dimension | Points | Pass criteria |
|---|---|---|
| Taxonomy completeness | 20 | All eight families (or a documented subset of ≥6) in the table |
| Signal/reactor correctness | 20 | Every row has correct signal + reactor; DCQCN↔PFC coupling called out |
| Fabric mapping | 20 | Selection matrix populated for RoCEv2 **and** InfiniBand |
| Citations | 20 | Each family points to its primary source (paper / RFC / IBTA chapter / UEC spec section) |
| Trade-off reasoning | 20 | At least one sentence per family on *when it fails*, not just how it works |

A submission scoring < 60 should be sent back for revision.

## 5. Common mistakes

- **Treating DCQCN and PFC as alternatives.** They are co-deployed. A write-up
  that says "use DCQCN *instead of* PFC" is wrong.
- **Claiming InfiniBand needs PFC.** IB has its own credit-based link-level
  flow control; PFC is an Ethernet mechanism.
- **Mixing RDMA with TCP CC families.** BBR/CUBIC/DCTCP do not run on
  RDMA QPs. Keep the two columns separate in the taxonomy.
- **Ignoring switch requirements for INT schemes.** HPCC and PowerTCP need
  switch-side INT; writing them up as pure host algorithms is wrong.
- **Treating TIMELY/Swift as drop-in replacements for DCQCN.** They are
  deployable where ECN marking is unavailable but generally underperform on
  heavy incast; this is the main failure mode to call out.
- **Citing vendor blog posts as primary sources.** Vendor docs are useful for
  defaults; primary citations should go to the SIGCOMM/NSDI/IBTA/UEC source.

## 6. References

Primary sources (not vendor blog posts):

- DCTCP: M. Alizadeh et al., "Data Center TCP (DCTCP)," ACM SIGCOMM 2010.
- DCQCN: Y. Zhu et al., "Congestion Control for Large-Scale RDMA Deployments,"
  ACM SIGCOMM 2015.
- TIMELY: R. Mittal et al., "TIMELY: RTT-based Congestion Control for the
  Datacenter," ACM SIGCOMM 2015.
- Swift: G. Kumar et al., "Swift: Delay is Simple and Effective for
  Congestion Control in the Datacenter," ACM SIGCOMM 2020.
- HPCC: Y. Li et al., "HPCC: High Precision Congestion Control," ACM SIGCOMM
  2019.
- PowerTCP: V. Addanki et al., "PowerTCP: Pushing the Performance Limits of
  Datacenter Networks," USENIX NSDI 2022.
- BBR: N. Cardwell et al., "BBR: Congestion-Based Congestion Control," ACM
  Queue 2016.
- InfiniBand Architecture Specification, Volume 1, Chapter on Congestion
  Control — IBTA. See https://www.infinibandta.org/ibta-specification/ for
  access.
- Ultra Ethernet Consortium, UET specification (congestion control sections) —
  https://ultraethernet.org/ (member access or published summaries).

Vendor references useful for implementation but **not** citation of claims:

- NVIDIA DOCA / `mlnx-tools` documentation on DCQCN / RoCE (reaction-point
  state machine knobs). See https://docs.nvidia.com/.
- Mellanox/NVIDIA "What Just Happened" and Spectrum-X documentation for the
  switch side of marking thresholds.

Governance / assurance context (listed in the work-packet source policy but
only tangentially relevant here — flagged for completeness, not quoted as CC
sources):

- OWASP Machine Learning Security Top 10 — https://owasp.org/www-project-machine-learning-security-top-10/
- MITRE ATLAS — https://atlas.mitre.org/
- NIST AI Risk Management Framework — https://www.nist.gov/itl/ai-risk-management-framework
