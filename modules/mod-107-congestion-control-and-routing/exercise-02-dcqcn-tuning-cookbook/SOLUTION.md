# exercise-02 — DCQCN Tuning Cookbook — SOLUTION

## 1. Solution overview

The learner is asked to produce a **cookbook**: a short, operational document
that tells another engineer how to tune DCQCN on a RoCEv2 pod — which knobs
exist, what each one does, how to pick a starting point, how to measure, and
how to react when the fabric misbehaves. The exercise is deliberately a
procedure, not a research survey; the research view lives in `exercise-01`.

This reference answer is written as the finished cookbook. A grader can map
each section of a learner submission onto the matching section here.

Important framing: **DCQCN cannot be tuned in isolation from PFC and from the
switch's ECN-marking profile.** Three control loops are involved:

1. Switch: WRED/ECN marking curve (`Kmin`, `Kmax`, `Pmax`).
2. Receiver NIC (Notification Point / NP): CNP generation rate.
3. Sender NIC (Reaction Point / RP): rate-based AIMD state machine
   (`Rai`, `Rhai`, `Alpha update timer`, `Fast-recovery threshold`, etc.).

PFC watermarks and headroom sit under all three and prevent drops while DCQCN
is reacting. Tune them together.

## 2. Worked answer or implementation

### 2.1 The knob inventory

Group the knobs by where they live. Specific default *values* vary by NIC
firmware and switch NOS, so the cookbook calls out the **knob**, its
**purpose**, and the **direction** of tuning; absolute defaults should be
read out of the vendor's current release notes.

#### Switch side (ECN marking + PFC watermarks)

| Knob | Lives in | Purpose | Tune direction |
|---|---|---|---|
| `Kmin` | Switch WRED/ECN profile (per-queue) | Queue depth where marking starts | Lower → mark earlier → lower latency, more rate backoff |
| `Kmax` | Switch WRED/ECN profile | Queue depth where marking reaches `Pmax` | Lower → steeper marking |
| `Pmax` | Switch WRED/ECN profile | Max marking probability | Higher → more aggressive backoff signals |
| PFC XOFF threshold | Switch ingress buffer admission | Depth at which PAUSE is issued upstream | Higher → PFC fires less; too high → drops |
| PFC headroom | Switch ingress buffer admission | Reserved buffer to absorb in-flight after XOFF | Must cover BDP of longest in-flight link |
| Lossless priority mapping | Switch QoS | Which 802.1p priorities are PFC-enabled | Narrow to what actually needs it (see `exercise-04`) |

#### Receiver NIC (Notification Point)

| Knob | Purpose | Tune direction |
|---|---|---|
| CNP generation interval (`min_time_between_cnps`) | Rate-limit of CNPs per flow | Lower → more responsive, more CNP traffic |
| CNP DSCP / priority | Which class CNPs ride on | High-priority, non-PFC class (see `exercise-04`) |

#### Sender NIC (Reaction Point)

| Knob | Purpose | Tune direction |
|---|---|---|
| `Alpha update timer` | How often the RP recomputes its congestion estimate | Shorter → faster reaction, more oscillation |
| `Rai` (Rate active-increase step) | Additive increase per period in Active Increase | Larger → faster recovery, more overshoot |
| `Rhai` (Rate hyper-active-increase step) | Larger additive increase after sustained no-CNP | Larger → faster full recovery |
| `Fast-recovery threshold` | Threshold number of CNP-free periods before leaving Fast Recovery | Higher → longer recovery, smoother rate |
| Minimum rate | Floor rate while backing off | Non-zero keeps small flows alive |

Exact vendor field names differ (e.g., Mellanox exposes these via
`mlxconfig` / `sysfs` under `/sys/class/net/<dev>/ecn/roce_np` and
`/.../roce_rp`; precise field names should be read from the current ConnectX
firmware guide). <!-- needs-research: cite the exact `mlxconfig` / `sysfs`
field paths for the ConnectX revision in use at the learner's site -->

### 2.2 The cookbook procedure

The following six-step procedure is what a learner should produce. It is
written to be executable on a two-tier or three-tier RoCEv2 pod.

**Step 1 — Baseline the fabric before changing a single knob.**

- Record: link rate, oversubscription ratio at each tier, max expected incast
  fan-in, typical flow size distribution, switch ingress buffer size.
- Compute the **bandwidth-delay product** for the longest end-to-end path
  (`BDP = link_rate × RTT`). This is the lower bound for the sum of
  `Kmin + (Kmax − Kmin) / 2` plus PFC headroom: the fabric must be able to
  hold a BDP's worth of in-flight data before PFC is forced to fire.
- Record the current DCQCN RP/NP defaults and switch marking profile.

**Step 2 — Set the PFC watermarks first.**

PFC must *never* be the first mechanism to fire; DCQCN must get the first
word. Order of thresholds, from lowest to highest, must be:

```
Kmin  <  Kmax  <  PFC XOFF threshold  <  buffer exhaustion
```

If this inequality is violated, PFC will trip before marking saturates, and
DCQCN cannot learn. Set PFC headroom to cover BDP across the longest
upstream link.

**Step 3 — Place CNP on its own traffic class.**

CNPs must not be PFC-paused (otherwise the backoff signal is itself
congested). Put CNP on a dedicated high-priority, **non-lossless** class.
Typical choice on NVIDIA: DSCP 48, priority 6 — but confirm against the
QoS plan in `exercise-04`.

**Step 4 — Start with vendor-recommended DCQCN defaults.**

Use the current vendor recipe as the starting point. Record the values; do
not hand-tune until you have measurements that justify a change. For
ConnectX, the "RoCE RP/NP default" profile in the current NVIDIA DOCA /
firmware release is the baseline. <!-- needs-research: name the current DOCA
release used in the lab and record its default RP/NP values before the
learner mutates them -->

**Step 5 — Drive load with a known workload and read five signals.**

The five signals to watch, in order of priority:

1. PFC pause counters (`npkt_tx_pause`, `rx_pause`) on all switch ports.
   Any non-zero rate on a port carrying production traffic is a signal.
2. ECN-marked packet counters on the switch (per-queue).
3. CNP counters on NICs (`np_cnp_sent`, `rp_cnp_handled`).
4. Application tail latency (p99, p999) — the actual SLO.
5. Goodput / goodput loss relative to the uncongested baseline.

A good DCQCN tune shows: steady non-zero ECN marks, modest CNP volume,
**zero to near-zero PFC pause frames**, app latency within SLO.

**Step 6 — React to anti-patterns.**

| Symptom | Diagnosis | First change to try |
|---|---|---|
| High PFC pause rate, low ECN marks | Marking curve too shallow; PFC firing before DCQCN reacts | Lower `Kmin`; raise `Pmax` |
| PFC pause storms (sustained) | Head-of-line blocking spreading through fabric | Investigate victim flow; consider narrower PFC-enabled class; check headroom |
| High ECN marks, high CNPs, low goodput | RP overreacts | Lower `Alpha update timer` aggressiveness; raise `Rai`/`Rhai` for faster recovery |
| App latency spiky even with low PFC | Queue oscillation | Raise `Kmin` slightly; verify CNP class is not oversubscribed |
| CNPs rare, bad goodput | CNPs lost (PFC-paused, or on wrong class) | Move CNP to dedicated non-PFC class |
| Small flows starve | Minimum rate at 0 | Raise RP minimum rate above 0 |

### 2.3 Worked numeric example (illustrative, not vendor-prescriptive)

Scenario: single-rail 400 GbE RoCEv2 leaf-spine with ConnectX-7 NICs,
Spectrum-class switch, ~2 µs intra-pod RTT.

- BDP ≈ `400 Gb/s × 2 µs = 800 Kb = 100 KB`. Plan for ≥100 KB of in-flight
  per port before PFC fires.
- Ordering: start with `Kmin = 150 KB`, `Kmax = 1500 KB`, `Pmax = 1.0`, PFC
  XOFF well above `Kmax`. These numbers are placeholders meant to illustrate
  the ordering; **actual values must be read from the switch vendor's current
  Spectrum/Trident/Tomahawk CC recipe**.

<!-- needs-research: replace the placeholder Kmin/Kmax/Pmax with the vendor
Spectrum-X / Tomahawk 5 / Trident 4 reference profile numbers once the
learning file's target fabric is pinned -->

## 3. Validation steps

A tuned DCQCN pod passes if **all** of the following hold during a
representative training step over at least 10 minutes of load:

- [ ] Switch PFC pause TX rate is below 1 pause/s/port on all production
      ports (treat any sustained PFC as a failure).
- [ ] Switch ECN marks are non-zero on bottleneck queues (otherwise the
      marking curve never activates).
- [ ] CNPs flow — `np_cnp_sent ≠ 0` on affected destinations.
- [ ] Application p99 completion time within SLO (defined by the learner
      for their workload).
- [ ] Goodput within 5% of the uncongested microbenchmark on the same
      topology.
- [ ] The threshold-ordering inequality holds at every switch:
      `Kmin < Kmax < PFC XOFF`.
- [ ] CNP class is non-PFC and non-oversubscribed.

For the *cookbook deliverable* (the document itself), the grading criteria
in §4 are what matters.

## 4. Rubric or review checklist

| Dimension | Points | Pass criteria |
|---|---|---|
| Knob inventory | 20 | All three groups (switch, NP, RP) covered with purpose + tune direction |
| Threshold ordering | 15 | Inequality `Kmin < Kmax < PFC XOFF` stated and explained |
| CNP class placement | 10 | CNP placed on dedicated non-PFC class, cited |
| Baseline procedure | 15 | BDP computed, defaults recorded before tuning |
| Monitoring signals | 15 | PFC pause, ECN mark, CNP, latency, goodput — all five present |
| Reaction table | 15 | At least four anti-pattern → remediation rows |
| Vendor neutrality + safety | 10 | No tune directions proposed without a measurement; placeholder values flagged |

Submissions that propose specific numeric values without citing a vendor
baseline *and* without a measurement-driven justification should lose points
in "Vendor neutrality + safety" — DCQCN is not a one-size-fits-all tune.

## 5. Common mistakes

- **Tuning DCQCN with PFC off.** DCQCN assumes PFC holds the fabric
  lossless while the RP state machine converges; disabling PFC as a
  "shortcut" produces packet drops that DCQCN doesn't recover from well.
- **Raising `Kmin` above the PFC XOFF threshold.** Breaks the ordering
  inequality; PFC fires before DCQCN marks, DCQCN never learns.
- **Leaving CNP on a PFC-enabled class.** CNPs get paused, DCQCN flies
  blind, PFC storms.
- **Cranking RP `Rai/Rhai` without lowering `Alpha update timer`.** Faster
  recovery with slow congestion estimates causes oscillation.
- **Copy-pasting one vendor's defaults onto another vendor's silicon.**
  Default profiles are tied to buffer size and port-count assumptions.
- **Tuning on goodput alone.** p99 and PFC counters move faster than
  goodput; a rig that passes goodput can still be head-of-line-blocking.
- **"Turning everything up" without measurement.** Record defaults before
  changing. Change one group at a time. Diff.

## 6. References

- Zhu, Y. et al., "Congestion Control for Large-Scale RDMA Deployments,"
  ACM SIGCOMM 2015 — the DCQCN paper. Primary citation for the RP/NP state
  machine.
- IEEE 802.1Qbb-2011 — Priority-based Flow Control (PFC). Primary citation
  for the PFC watermark semantics.
- RFC 3168 — The Addition of Explicit Congestion Notification (ECN) to IP.
- NVIDIA DOCA / ConnectX firmware documentation — operational reference for
  `mlxconfig`, `sysfs` paths, and vendor-default RP/NP profiles. Pin the
  release used. See https://docs.nvidia.com/.
- NVIDIA Spectrum-X documentation — operational reference for switch-side
  marking profiles. See https://docs.nvidia.com/.
- Broadcom Trident/Tomahawk QoS architecture guides — operational reference
  for the equivalent switch-side knobs on merchant silicon.
- `exercise-04` of this module for the QoS traffic-class mapping that CNP,
  RoCE, and storage classes should sit in.
- `exercise-01` of this module for the research context and why DCQCN is
  chosen over TIMELY/HPCC/etc. on most RoCEv2 fabrics.

Work-packet governance sources (listed for completeness per source policy,
not cited for any CC claim):

- OWASP Machine Learning Security Top 10 — https://owasp.org/www-project-machine-learning-security-top-10/
- MITRE ATLAS — https://atlas.mitre.org/
- NIST AI RMF — https://www.nist.gov/itl/ai-risk-management-framework
