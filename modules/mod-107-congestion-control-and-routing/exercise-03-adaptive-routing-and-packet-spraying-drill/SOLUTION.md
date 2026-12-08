# exercise-03 — Adaptive Routing and Packet Spraying Drill — SOLUTION

## 1. Solution overview

The exercise is a drill: given a two-tier Clos with ECMP on by default, walk
through what changes when the pod turns on **adaptive routing (AR)** or
**packet-level spraying**, and produce a runbook entry that an on-call
engineer can use to enable one of them safely.

The drill has two parts:

1. A **mode-comparison** page — ECMP vs. flowlet switching vs. AR vs. spray —
   with the trade-offs made explicit.
2. A **worked enablement** on one of the three fabrics in the curriculum
   (RoCEv2 on NVIDIA Spectrum-class, Broadcom Tomahawk, or InfiniBand), ending
   in a validation checklist.

Key framing: load-balancing modes exist on a **granularity spectrum**:

```
per-flow 5-tuple (ECMP)   →   per-flowlet   →   per-packet (spray)
coarser                                              finer
OOO risk: none            →   small         →   high (NIC must reorder)
Rebalance latency: slow   →   ms            →   µs
Switch capability needed: least ... → most (telemetry + per-pkt selection)
NIC capability needed:    none ... → most (OOO handling, reorder buffer)
```

AR sits in the middle: it *chooses* the next hop dynamically, but may be
flow-granular, flowlet-granular, or per-packet depending on vendor.

## 2. Worked answer or implementation

### 2.1 Mode-comparison table

| Mode | Granularity | Reorder at receiver? | Switch requirement | NIC requirement | Typical vendor |
|---|---|---|---|---|---|
| ECMP | Per-5-tuple flow | No | Hash function | None | Any Clos |
| Flowlet switching | Flow burst, gap-triggered | Rare (gap sized > reorder window) | Flowlet detector, timer | None (minimal) | Cisco CONGA, Broadcom DLB |
| Adaptive Routing (switch) | Per-flow or per-flowlet w/ load-aware pick | Rare if flowlet; occasional if per-packet | Queue/link-utilisation telemetry, port selector | AR-aware NIC for OOO ACK semantics | NVIDIA Quantum (IB AR), Spectrum-X, Broadcom AR |
| Packet-level spraying | Per packet | Yes, always | Round-robin or weighted hash per packet | **Must** reassemble OOO | AWS SRD / EFA, UET-class transports |

### 2.2 How to decide which mode to turn on

A three-question decision tree:

1. **Do the NICs handle out-of-order (OOO) delivery?**
   - *No* → ECMP only (or very conservative flowlet with a large gap timer).
   - *Yes, per flowlet* → ECMP + flowlet or vendor AR with flowlet granularity.
   - *Yes, per packet* → full AR or packet spraying become viable.

2. **Does the transport reassemble, or does the app see OOO directly?**
   - Standard RoCEv2 QP: no OOO above the NIC without AR-aware firmware.
   - UET / SRD / Spectrum-X RoCE Adaptive: reassembles under the hood.

3. **What is the worst-case traffic pattern?**
   - All-to-all collective on a non-rail-optimised Clos → biggest win from
     AR/spray because elephant-flow collisions dominate under ECMP.
   - Read-heavy storage traffic (fewer, longer-lived flows) → ECMP + careful
     hash is often enough; AR adds complexity without big wins.

### 2.3 Worked enablement — NVIDIA Spectrum-X RoCE Adaptive Routing

The procedure below mirrors what the on-call runbook entry should contain.
Numeric defaults and exact field names must be read from the current NVIDIA
DOCA / Spectrum-X release notes rather than hard-coded here.

<!-- needs-research: pin the Spectrum-X / DOCA release used by the learner's
site and record exact enablement commands + their defaults -->

1. **Pre-flight.**
   - Confirm NIC firmware supports RoCE AR with OOO-tolerant QP semantics on
     the ConnectX generation in use.
   - Confirm every switch in the ECMP group is AR-capable; mixing
     AR-capable and non-AR switches in the same group breaks the invariant
     that all paths are observable to the AR decision.
   - Confirm PFC headroom is sized for the *longest* alternate path, not
     just the shortest (AR will push packets onto alternates).
   - Record baseline all-to-all collective time and tail latency on the
     unmodified ECMP config.

2. **Enable on switches.**
   - Turn on AR at the ECMP-group level, not globally. Exclude storage /
     control-plane groups unless explicitly required.
   - Select AR granularity: flowlet (safe default) or per-packet (requires
     NIC OOO handling confirmed above).
   - Enable the telemetry the AR decision uses (per-port queue depth,
     link utilisation). On Spectrum-class hardware this is typically on by
     default when AR is turned on; verify.

3. **Enable on NICs.**
   - Mark the affected QPs as AR-safe (vendor-specific; often an
     attribute on QP create). On ConnectX this involves firmware flags; the
     exact names should come from the current NVIDIA guide, not from here.
   - Verify OOO reorder buffer is sized for `BDP × spray_factor`.

4. **Load-drive + observe.**
   - Re-run the baseline collective. Record goodput, tail latency, OOO
     counters (if exposed).
   - Watch for: PFC pause spikes on alternate paths (headroom too small),
     reorder-buffer overflows on NICs (buffer too small), ECMP-group
     imbalance counters.

5. **Ratchet or roll back.**
   - If goodput improves with no PFC/overflow increase, leave on.
   - If PFC increases on alternates, raise headroom first before giving up.
   - If reorder overflow on NICs, step down to flowlet granularity.
   - If the collective is slower, roll back and open a case.

### 2.4 InfiniBand AR note

IB has had AR since Quantum-class switches. Mechanics differ:

- The **Subnet Manager (SM)** distributes AR Groups and per-group tables.
- AR decisions are per-destination-LID per-group.
- The HCA must enable Adaptive Routing Notification (ARN) handling; OOO
  semantics depend on the service type (RC vs. UD).
- There is no PFC on IB; link-level credit flow control prevents drops.

An IB-flavour drill replaces step 2 above with:
"Define AR Groups in the SM configuration; set `arn_enable` on the HCA
ports in the affected partition."

### 2.5 Packet-spraying note (SRD / UET)

With SRD on AWS EFA and with Ultra Ethernet Transport, *spraying is the
default* — the transport is designed to reassemble OOO packets. In those
environments the drill is inverted: the question is not "should I turn on
spray?" but "is my fabric correctly configured to spray evenly, and is my
per-flow reorder buffer large enough?" See `exercise-05` for the SRD/UET
comparative view.

## 3. Validation steps

An AR or spray enablement is validated if:

- [ ] A bandwidth-intensive all-to-all (e.g., NCCL alltoall at the pod's
      target message size) shows equal or higher goodput vs. the ECMP
      baseline.
- [ ] Tail latency (p99, p999) does not regress.
- [ ] PFC TX pause rate on switch ports does not increase (ideally
      remains at ~0).
- [ ] NIC reorder-buffer overflow / out-of-sequence counters are zero or
      bounded.
- [ ] Switch ECMP-group load distribution variance drops (e.g., coefficient
      of variation of per-port byte counts across the group). This is the
      direct evidence that AR/spray is doing its job.
- [ ] Rollback steps are documented and tested (disable AR; the pod must
      return to baseline).

For the **document deliverable**, the rubric in §4 governs.

## 4. Rubric or review checklist

| Dimension | Points | Pass criteria |
|---|---|---|
| Mode comparison | 20 | All four modes (ECMP, flowlet, AR, spray) in a single table with granularity, OOO, switch/NIC requirements |
| Decision tree | 15 | Three-question (or equivalent) flow for picking a mode, tied to NIC OOO support |
| Enablement procedure | 20 | Pre-flight → enable switch → enable NIC → load-drive → ratchet/rollback, in order |
| Rollback | 10 | Rollback step explicitly documented; one-command disable |
| Measurement | 15 | Baseline + post-enable measurement for goodput, p99, PFC, ECMP variance |
| IB variant called out | 10 | SM-side AR setup mentioned; PFC absence noted |
| Spray transport variant called out | 10 | SRD/UET paragraph; reorder-buffer sizing mentioned |

## 5. Common mistakes

- **Turning on packet spray on a stock RoCEv2 fabric.** Standard RoCEv2 QPs
  do not tolerate OOO without AR-aware firmware; spraying will drive
  spurious NAKs and tank goodput.
- **Enabling AR globally.** The right scope is per-ECMP-group or per-traffic
  class. Storage and control-plane classes often shouldn't spray.
- **Forgetting to raise PFC headroom on alternate paths.** AR will push
  bursts onto longer paths; if headroom was sized for the shortest path,
  PFC fires on the alternates.
- **Confusing flowlet with per-packet.** Flowlet switching uses a time-gap
  heuristic; per-packet spraying does not. They have very different OOO
  profiles.
- **Using switch ECMP-group imbalance as the only metric.** You need the
  app-level metric (collective time, tail latency) too; a balanced fabric
  that produces reorder-buffer overflow is not an improvement.
- **Omitting the rollback.** A runbook entry without a one-step rollback
  is not a runbook entry.
- **Treating IB AR as an Ethernet-AR knob.** SM-driven, no PFC — a
  different operational model.

## 6. References

Primary / standards:

- InfiniBand Architecture Specification, Volume 1 — Adaptive Routing / ARN
  sections. IBTA. https://www.infinibandta.org/ibta-specification/.
- "CONGA: Distributed Congestion-Aware Load Balancing for Datacenters,"
  M. Alizadeh et al., ACM SIGCOMM 2014 — flowlet switching foundations.
- "Letting off STEAM: Distributed Flow-Level Load Balancing via
  Flowlet-Granularity Path Selection," subsequent SIGCOMM/NSDI work on
  flowlet-based load balancing.
- "A Cloud-Scale Characterization of Remote Procedure Calls" and related
  AWS SRD talks / papers for packet spraying context — see AWS reInvent
  talks on EFA and the SRD paper (listed in `exercise-05`).

Vendor documentation (operational reference, not cited for claims):

- NVIDIA Spectrum-X and InfiniBand Adaptive Routing documentation.
  https://docs.nvidia.com/.
- Broadcom Tomahawk and Trident switch architecture guides for Dynamic
  Load Balancing (DLB) / flowlet modes.
- Cisco Nexus flowlet switching and dynamic load balancing documentation.

Cross-reference inside this module:

- `exercise-02` — DCQCN tuning cookbook; PFC headroom interacts with AR
  path selection.
- `exercise-04` — QoS mapping; AR should be scoped per class.
- `exercise-05` — SRD/UET/Aquila comparative read; context for native
  packet-spraying transports.

Work-packet governance sources (listed for completeness, not cited for any
routing claim):

- OWASP Machine Learning Security Top 10 — https://owasp.org/www-project-machine-learning-security-top-10/
- MITRE ATLAS — https://atlas.mitre.org/
- NIST AI RMF — https://www.nist.gov/itl/ai-risk-management-framework
