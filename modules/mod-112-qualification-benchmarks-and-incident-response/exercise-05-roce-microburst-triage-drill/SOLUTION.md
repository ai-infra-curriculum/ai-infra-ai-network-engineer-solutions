# exercise-05 — RoCE Microburst Triage Drill · Reference Solution

## 1. Solution overview

A *microburst* on a RoCEv2 fabric is a sub-second spike of concurrent
traffic to one egress port whose instantaneous rate exceeds the port's
drain rate. The port's buffer absorbs part of the burst; the rest
either triggers PFC (lossless mode) or is dropped (DCQCN-only mode).
Either way, training throughput collapses for 10–500 ms, every
collective involving that port stalls, and the fabric looks healthy
30 seconds later when the on-call engineer logs in.

Microbursts are therefore *the* RoCE incident class most likely to
produce "my job is slow and I don't know why" tickets that reproduce
rarely and leave no trace at minute granularity.

This drill provides:

- A **signal catalogue** — which counters, at which granularity,
  reveal a microburst that the default dashboards hide.
- A **triage path** from symptom to root cause (which switch,
  which queue, which sender).
- A **remediation ladder** — when ECN tuning is enough, when PFC
  changes are needed, when the real fix is a workload or topology
  change.
- A **rubric** for grading a learner-authored RoCE microburst runbook.

### Scope

- RoCEv2 only; InfiniBand microbursts have different signals (credit
  loop and SM-visible congestion counters) and are out of scope here.
- Assumes a PFC-enabled lossless deployment with DCQCN as the
  end-to-end congestion control. Lossy / lossless-without-PFC
  deployments are flagged where the triage diverges.

## 2. Implementation

### 2.1 What a microburst looks like

A microburst is defined by its time scale: it is shorter than the
telemetry interval of a normal dashboard (usually 15 s or 60 s), so the
average rate on the dashboard looks fine. The signal is in the
*counter deltas* at a much finer interval, in the *buffer-level*
counters, and in the *PFC pause* counters.

Workload symptoms that should trigger this drill:

- NCCL / allreduce step time has a long tail — median is normal,
  p99 is 2–10× median.
- Per-rank step time histograms show a bi-modal distribution; fast
  steps and slow steps at a steady ratio.
- Fabric dashboard shows no obvious congestion on a 1-minute average.
- The slowest rank changes across runs (so it isn't a single bad
  node).

If a ticket matches all four, read it as a microburst until proven
otherwise.

### 2.2 Signal catalogue

Counters needed, grouped by vantage.

**Switch — per-port, per-priority, sampled at ≥ 1 Hz:**

- `PFC Tx frames` per priority (count of pause frames sent — i.e.,
  how often this ingress asked its neighbour to stop).
- `PFC Rx frames` per priority (count of pause frames received).
- `PFC pause duration` (cumulative microseconds the port was paused)
  — this is the single most diagnostic counter on a lossless fabric.
- `ECN marked packets` per priority (count of packets the switch
  marked CE because the AQM threshold was crossed).
- `Buffer occupancy` / `max buffer utilisation` per-queue, high-water
  mark since last clear.
- `Tail drops` per queue (packets discarded due to buffer overflow —
  must be zero on a lossless priority; non-zero means PFC did not
  trigger in time).
- `Out-of-buffer` / `ingress drops` — distinct from tail drops;
  attributed to the ingress, not the egress.

**Host NIC — per-HCA, per-priority, sampled at ≥ 1 Hz:**

- `rx_pause` / `tx_pause` per priority (ethtool `-S` or `rdma stats`).
- `np_cnp_sent` / `rp_cnp_handled` (DCQCN-side CNP counters).
- `out_of_buffer`, `out_of_sequence` (receive-side).

**Flow level — IPFIX/sFlow at line rate if available:**

- Per-flow byte rate at 1 s granularity.
- Per-(src, dst) 5-tuple hash of hot flows.

Counter *deltas* over sub-second windows are what matters; raw
counter values accumulated since boot are nearly useless.

### 2.3 The triage path

```
Workload symptom (long-tail step time; bi-modal histogram)
│
├─ Switch PFC Tx pause duration > 0 μs on a priority used by training?
│    No  → microburst is not PFC-visible; go to DCQCN branch.
│    Yes → PFC branch:
│      - Identify the egress port whose pause duration is spiking.
│      - For that port: PFC Rx on neighbour = PFC Tx here; walk upstream
│        one hop and confirm the *ingress* side of the same priority
│        shows Rx pause.
│      - If buffer occupancy is at the PFC threshold for the duration
│        of the pause: PFC triggered correctly; pause is visible to
│        senders.
│      - If buffer occupancy *exceeds* the PFC threshold during pause:
│        PFC threshold is too close to buffer size — tune down.
│      - If pause duration is a steady low rate on many ports, it is
│        a normal elephant-flow signal; not an incident.
│      - If pause duration is concentrated on one port with one SL/
│        priority: a sender is bursting; identify it via sFlow at the
│        same timestamp.
│
├─ ECN marked packet rate on the priority elevated? CNPs seen on
│  senders?
│    Yes → DCQCN branch:
│      - ECN is marking; senders should throttle. Check
│        `rp_cnp_handled` on the senders — if increasing, DCQCN is
│        responding. If CNPs are being generated but senders are
│        not reacting (`rp_cnp_handled` flat), DCQCN is not
│        correctly configured on the sender NICs.
│      - If CNPs generated and handled and buffer occupancy still
│        spikes: AQM threshold is too high for the burst rate; tune
│        down.
│      - If CNPs are not generated: the switch's ECN AQM profile is
│        off or the DSCP/PCP mapping on the egress does not include
│        the training priority.
│
├─ Tail drops on a lossless priority?
│     Yes → severe failure. PFC failed to trigger in time, or PFC is
│     not configured for this priority at all. This drops RDMA
│     packets, which triggers NACK + go-back-N retransmission;
│     application sees seconds of stall per drop.
│     - Immediate: confirm PFC is enabled on the priority in
│       question on both switch and NICs (ethtool / mlnx-config).
│     - Follow with buffer/PFC threshold tuning.
│
└─ No PFC pause, no ECN marks, no drops, workload still bi-modal
     → Not a fabric microburst. Walk back to NCCL debug
     (exercise-04) and look for framework-side causes (dataloader
     stall, uneven tensor sharding).
```

### 2.4 Capturing evidence at 1 Hz

A working RoCE triage requires a per-switch sampler at ≥ 1 Hz because
default telemetry pipelines usually sample at 10–30 s and miss the
burst. Three practical options:

- **gNMI streaming telemetry** at 1 s subscriptions on PFC / ECN /
  buffer counters. Preferred on vendor OSes that support it. See
  mod-109/exercise-03 for the streaming subscription pattern.
- **Vendor telemetry agents** writing to Prometheus every 1 s.
  Verify the exporter actually sends at the configured interval; many
  default to 15 s and silently clamp.
- **Snapshot loop** as a fallback: a sidecar running
  `show interface priority-flow-control`, `show interface
  priority-counters`, or vendor-equivalent `nv show` commands in a
  1 s loop and parsing deltas. Lossier and more CPU-intensive, but
  works on any OS.

Capture the same host-side counters at the same rate from the
suspect node set (`ethtool -S`, `rdma stats`) so the two sides can be
joined on timestamp.

### 2.5 Worked triage — long-tail NCCL step times

**Symptom.** PyTorch training reports mean step time 0.84 s, p99 step
time 6.2 s. The slow steps occur ≈ every 90 s. No obvious bad node;
across 3 reruns the slow rank index changes.

**Capture:** 10 minutes of 1 Hz counters on every leaf, every spine,
every NIC. Join by timestamp.

**Observe:**

- One spine port shows PFC Tx pause duration spikes of 150–300 μs,
  every 60–90 s, coincident with the p99 step times.
- The spine port's neighbour leaf shows PFC Rx pause on the same
  priority at the same timestamps.
- ECN marked packet rate on the spine port rises ahead of each PFC
  pause.
- `rp_cnp_handled` on every sender increments but senders continue
  to inject at line rate.
- `np_cnp_sent` on the suspect receiver matches the ECN mark count.

**Interpretation:** DCQCN is reacting too slowly for the arrival
rate; AQM threshold is too high and PFC is the last line of
defence. Many senders funnel into one spine port (the
all-reduce reduction tree is converging there), which is the
expected microburst geometry.

**Remediation ladder** (in order of blast radius):

1. **Rail / topology re-check.** Is the slow port on the rail-optimised
   path, or is traffic crossing rails? A rail-optimised allreduce
   should not funnel into a single spine port; if it is, the
   NCCL topology may have detected a sub-optimal tree.
2. **DCQCN AQM tuning.** Lower `Kmin` (ECN mark threshold onset) on
   the suspect priority; raise CNP generation aggressiveness. Vendor
   docs (Cisco, Arista, NVIDIA Cumulus/NVOS) define the knobs;
   changes are per-priority, per-port, or per-queue depending on OS.
3. **PFC headroom tuning.** Raise the PFC trigger threshold /
   headroom so PFC fires earlier; lower buffer high-water. Keeps
   the fabric lossless at the cost of larger pause durations under
   congestion.
4. **Reduce fan-in at the application layer.** Change the NCCL
   algorithm (Ring instead of Tree for very large reductions) so the
   reduction geometry does not funnel.
5. **Topology change.** Add an uplink on the hot spine port, or
   re-wire the rail-optimised bundle. This is the last resort — it
   is expensive and slow.

Confirm each rung with a 10-minute workload re-run and 1 Hz capture;
stop climbing the ladder as soon as the p99 step time is within
tolerance.

### 2.6 A written runbook — mandatory content

The learner deliverable is a RoCE-microburst runbook. It must include:

- The signal catalogue (§2.2).
- The triage path (§2.3) translated to the site's specific switch
  models and counter names.
- The 1 Hz capture mechanism (§2.4).
- A remediation ladder (§2.5) with the specific knob names and
  default values for the site's switch OS.
- An example runbook entry that walks through a worked triage.
- A rollback plan for every remediation step (what the previous
  value was, where it is committed).

Runbooks that lack the rollback plan are routinely written during an
incident and lost during the next one; make it an explicit section.

## 3. Validation steps

- **Signal verification.** On a lab RoCE pod, confirm that every
  counter in §2.2 is reachable, labelled, and refreshes at ≥ 1 Hz.
  A counter the runbook names that is not actually accessible is a
  bug in the runbook.
- **Burst injection.** On a lab pod, run two `ib_write_bw` flows to
  the same destination port simultaneously while a third unrelated
  flow transits that port. Confirm:
  - The third flow's bandwidth dips for ~ms.
  - The destination switch port shows PFC Tx pause events.
  - The runbook's triage path localises the burst to the right
    port and priority.
- **DCQCN config check.** Deliberately disable ECN marking on one
  switch port and reproduce the burst. Confirm the runbook's "no CNPs
  seen" branch fires and the step is "verify ECN on this port".
- **Rollback drill.** Apply the DCQCN AQM tuning rung on a lab port,
  confirm the committed previous value is correctly recorded, then
  roll back.
- **Dashboard check.** Confirm the standard dashboards (mod-109
  deliverables) now surface the signals the runbook depends on.
  If the dashboard still only shows 60 s averages, the runbook is
  unusable at 3am.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|---|---|---|
| Signal catalogue covers PFC, ECN, buffer, drops, and host CNP counters | 15% | All five groups present with per-priority granularity. |
| Capture mechanism samples at ≥ 1 Hz and is explicitly named | 15% | gNMI / vendor exporter / snapshot loop specified. |
| Triage path routes to a specific remediation branch | 15% | Each branch names the knob to tune and the next step. |
| Remediation ladder is ordered by blast radius with rationale | 10% | Lowest-risk first; topology change last. |
| Every remediation step has a documented rollback value | 10% | Value + commit location. |
| Worked example traces symptom → counters → root cause → remediation | 15% | Concrete numbers, not "we saw congestion". |
| Lab validation plan includes burst injection | 10% | Microburst reproduction documented. |
| Distinguishes microburst from steady-state congestion | 5% | Named p99 behaviour and bi-modal histogram as signatures. |
| References official RoCE / DCQCN / RFC 8257 documentation | 5% | Links present; no invented thresholds. |

Pass bar: ≥ 70% total *and* signal catalogue + capture mechanism
both scored. Those two together are what distinguish a runbook that
can diagnose microbursts from one that only describes them.

## 5. Common mistakes

- **Averaging over 60 s.** The entire premise of a microburst is
  that it is invisible at that interval. Dashboards must sample at
  ≥ 1 Hz on the relevant counters or the microburst is unprovable.
- **Mistaking steady-state PFC for a microburst.** A fabric with a
  low steady PFC pause rate on many ports is handling
  elephant-flow congestion as designed; a microburst is a *spike*
  on a *single* port.
- **Tuning DCQCN without ECN verified.** If the switch is not
  marking, the senders have nothing to react to; tuning
  sender-side knobs does nothing. ECN on the egress and on the
  DSCP/PCP that the training class uses is the first check.
- **Treating tail drops on a lossless priority as an acceptable
  warning.** Any tail drop on a lossless RDMA priority is a
  hard-stop: packet-level loss triggers go-back-N and *seconds* of
  application stall per event.
- **Raising PFC thresholds without raising headroom.** PFC triggers
  earlier, which helps; but if upstream headroom cannot absorb the
  pause, PFC propagates and degrades more flows.
- **Chasing a new slow rank every run.** If the slow rank changes
  across runs but the slow *port* stays the same, the ticket
  belongs to the fabric team, not the ML team.
- **Reaching for a topology change on the first incident.** It is
  the correct remediation only after DCQCN and PFC tuning have
  been shown insufficient. A topology change on first symptom
  inflates the fix cost and commits to a decision before the
  signal justifies it.
- **Not capturing host-side CNP counters.** Without
  `rp_cnp_handled` you cannot tell whether DCQCN is reacting or
  the sender has DCQCN disabled. Host counters are not optional.
- **Rolling out a tuning change pod-wide before a canary.** Try it
  on one leaf or one priority; confirm the ladder step helps; then
  roll out. A bad tuning change makes every workload slow, not
  just the one you were triaging.

## 6. References

- IEEE 802.1Qbb (Priority-based Flow Control / PFC) — the standard
  governing the counters in §2.2:
  <https://standards.ieee.org/standard/802_1Qbb-2011.html>
- IEEE 802.1Qaz (Enhanced Transmission Selection / ETS) — ETS and
  DCB context for priority mapping:
  <https://standards.ieee.org/standard/802_1Qaz-2011.html>
- IETF RFC 8257 — "Data Center TCP (DCTCP): TCP Congestion Control
  for Data Centers" (ECN-based CC background relevant to DCQCN):
  <https://datatracker.ietf.org/doc/rfc8257/>
- IETF RFC 3168 — "The Addition of Explicit Congestion Notification
  (ECN) to IP":
  <https://datatracker.ietf.org/doc/rfc3168/>
- RoCEv2 specification — "InfiniBand Architecture Specification,
  Volume 1, Release 1.3 Annex A17" (RoCEv2):
  <https://www.infinibandta.org/ibta-specifications-download/>
- NVIDIA / Mellanox — Congestion Control (DCQCN) overview:
  <https://docs.nvidia.com/networking/display/mlnxofedv23010508/congestion+control>
- NVIDIA Cumulus Linux — RoCE configuration guide:
  <https://docs.nvidia.com/networking-ethernet-software/cumulus-linux/>
- NVIDIA / Mellanox OFED command reference (`ethtool -S`,
  `rdma stats`, host PFC/CNP counters):
  <https://docs.nvidia.com/networking/display/mlnxofedv23010508/ofed+command+reference>
- Arista EOS — PFC and ECN configuration guide (vendor doc used as
  an example of a RoCE-ready switch OS):
  <https://www.arista.com/en/support/product-documentation>
- Cisco Nexus — DCQCN / PFC configuration guide (vendor doc):
  <https://www.cisco.com/c/en/us/support/switches/nexus-9000-series-switches/products-configuration-guides-list.html>

<!-- Source-policy note: the module-level approved sources (OWASP ML
Top 10, MITRE ATLAS, NIST AI RMF) govern AI system risk and do not
cover RoCE congestion behaviour. IEEE 802.1Q standards, IETF RFCs
3168 / 8257, the IBTA RoCEv2 annex, and official vendor
documentation are the authoritative sources for this topic and are
used throughout. -->
