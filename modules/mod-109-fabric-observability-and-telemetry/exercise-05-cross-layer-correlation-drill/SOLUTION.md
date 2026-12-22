# exercise-05 — Cross-Layer Correlation Drill — Reference Solution

Reference implementation for the [exercise-05 brief](../../../lessons/mod-109-fabric-observability-and-telemetry/exercises/exercise-05-cross-layer-correlation-drill.md). This is the module's integrating exercise: execute the eight-step correlation protocol end-to-end on an incident trace and produce the SRE-facing post-mortem contribution.

## 1. Solution overview

The deliverable is `incident-walk.md`: a walk from "training is slow" to "specific device + action taken," with every query captured verbatim, every evidence cell backed by a snapshot, and a retrospective naming one concrete improvement for the next on-call rotation. Supporting artefacts land in `snapshots/` and `queries.md`.

Scenario used for the worked solution: the Chapter 6 reference walk's symptom class — a slow rank caused by port-side PFC heat driven by a degrading optic. Different enough from a trivial "watchdog storm" page that it exercises all eight steps.

Context assumed to be in place (from exercise-01, exercise-02, exercise-03): the catalogue's `fabric_*` series are live in Prometheus with the common labels, dashboards share a time cursor, and the NCCL profiler plugin emits per-rank collective histograms.

If the paired `traces/` directory is not available, the solution includes a `traces/generate.py` sketch (optional stretch) to plant the pathology into a Prometheus-format tarball.

Grade axes (summarised; full rubric below):

- Every one of the eight correlation steps appears with query / evidence / conclusion.
- Root-cause statement is device-specific, not generic.
- The retrospective names at least one catalogue gap and one dashboard improvement.
- The SRE-handoff block follows the Chapter 7 template exactly.

## 2. Worked answer or implementation

Full `incident-walk.md` text follows. Word count target: 1,500–3,000 words. Snapshots and PromQL blocks do not count against the limit.

```markdown
# Incident Walk — train-mix8x7b-v3 step time 1.8× baseline

## Section 1 — Context

- Incident ID: INC-20261208-0247
- Start: 2026-12-08 02:47 UTC (paged); symptom onset 02:15 UTC (post-fact)
- Duration at page: 32 minutes
- Affected job: train-mix8x7b-v3
- Comm: train-mix8x7b-v3-world
- Scope: 1024 ranks on Spectrum-X RoCE compute fabric (rails 0–7)
- On-call: ai-network-engineer (me); SRE peer paged; pager chain
  AI-INFRA-FABRIC (primary) → AI-INFRA-SRE (secondary) → PLATFORM-LEAD
  (escalation)
- Symptom: "step time 1.8× baseline for 32 minutes; p99 AllReduce
  elevated; ring appears to be waiting on at least one rank."

## Section 2 — The walk

### Step 1 — Confirm symptom in end-to-end layer (L5)

Goal: verify the SRE-reported step-time elevation is real and bound
the time window.

Query:

    histogram_quantile(0.99,
      sum by (le) (
        rate(coll_allreduce_latency_seconds_bucket{
          comm="train-mix8x7b-v3-world", msg_bucket="1GB"
        }[5m])
      )
    )

Evidence: baseline median p99 ≈ 55 ms; current p99 ≈ 101 ms.
Tail is 2× baseline; median is 1.4× baseline. Tail-dominant
profile — a small number of ranks are far slower than the rest.
Snapshot: snapshots/step1-allreduce-p99.png.

Conclusion: symptom real; profile is tail-driven, consistent with
"one or a few ranks are slow and the AllReduce ring is waiting."
Proceed to Step 2.

### Step 2 — Identify the slow rank (L5 → L4)

Goal: find the specific rank whose collective duration consistently
drives the tail.

Query:

    topk(5,
      max_over_time(
        coll_allreduce_rank_latency_seconds{
          comm="train-mix8x7b-v3-world"
        }[10m]
      )
    )

Evidence: rank 173 at 101.2 ms; rank 174 at 54.8 ms; rank 175 at
55.1 ms; the rest of the ring in the 54–56 ms band. The outlier
is consistent across 100+ steps; this is not a transient.
Snapshot: snapshots/step2-rank-topk.png.

Conclusion: rank 173 is the straggler. Proceed to Step 3.

### Step 3 — Map rank to host, GPU, NIC (L4)

Goal: translate the stable rank identity into a physical device
identity.

Query:

    coll_allreduce_rank_latency_seconds{
      comm="train-mix8x7b-v3-world", rank="173"
    } offset 0s

Evidence: labels on the series include host="dgx-22", gpu="5",
nic="mlx5_3". The scheduler's pod-placement file (Slurm host file
for this job) confirms rank 173 runs on dgx-22 GPU 5 attached via
NIC mlx5_3 on rail 3.
Snapshot: snapshots/step3-rank-labels.png.

Conclusion: dgx-22 GPU 5 NIC mlx5_3. Proceed to Step 4.

### Step 4 — Host-side SLIs (L4)

Goal: rule in or out GPU/NIC pathology on the identified host.

Queries:

    rate(DCGM_FI_DEV_NVLINK_REPLAY_ERROR_COUNT_TOTAL{
      host="dgx-22", gpu="5"
    }[5m])

    rate(DCGM_FI_DEV_PCIE_REPLAY_COUNTER{
      host="dgx-22"
    }[5m])

    rate(fabric_cnp_sent_ratio{
      host="dgx-22", nic="mlx5_3"
    }[5m])

Evidence:
- NVLink replay rate: 0.
- PCIe replay rate: 0.
- CNP send rate: 100× baseline (receiver side telling senders to
  slow down — NIC is being hammered).
- `fabric_cnp_handled_total` on the same NIC: 50× baseline.

Snapshot: snapshots/step4-host-sli.png.

Conclusion: GPU and intra-host paths healthy. Fabric path to/from
mlx5_3 is in heavy congestion. Rule out L4 cause; proceed to L3.

### Step 5 — Transport layer (L3) on the attached leaf port

Goal: determine whether congestion is on the path or on the device.

From the rail map (mod-106 artefact), dgx-22 NIC mlx5_3 attaches to
`leaf-rail3-07` port `Ethernet17`.

Queries:

    rate(fabric_pfc_pause_duration_ns_total{
      switch="leaf-rail3-07", port="Ethernet17", priority="3"
    }[1m]) * 60 / 1e6     # ms per minute

    fabric_ecn_marked_ratio{
      switch="leaf-rail3-07", port="Ethernet17", priority="3"
    }

    rate(fabric_port_rcv_discards_total{
      switch="leaf-rail3-07", port="Ethernet17", priority="3"
    }[1m])

    fabric_pfc_watchdog_storm_total{
      switch="leaf-rail3-07", port="Ethernet17"
    }

Evidence:
- PFC pause: 1200 ms per 1-minute window on priority 3.
  Catalogue critical threshold: > 10 ms/min. **Critical breach.**
- ECN mark ratio: 0.20 (20%). Catalogue critical: > 0.05.
  **Critical breach.**
- RcvDiscards: 0. Lossless guarantee holds — good sign, discards
  are not the symptom.
- PFC watchdog storm: 0. No storm yet.

Snapshot: snapshots/step5-leaf-sli.png.

Conclusion: the port is in "PFC-hot, ECN-hot" territory. Classical
DCQCN says WRED undersized OR an incast; need Step 6 to decide.

### Step 6 — Blast-radius scoping

Goal: is this one port, or the whole leaf (or spine)?

Query:

    topk(10, sum by (port) (
      rate(fabric_pfc_pause_duration_ns_total{
        switch="leaf-rail3-07", priority="3"
      }[5m])
    ))

Evidence:
- Ethernet17: 1.2e9 (the one we found)
- Ethernet3: 3.5e7
- Ethernet9: 2.8e7
- Ethernet1: 2.1e7
- all others < 1e7

Ethernet17 is roughly 30× the next-worst port on the same leaf.
This is not leaf-wide congestion.
Snapshot: snapshots/step6-port-topk.png.

Conclusion: anomaly localised to leaf-rail3-07 Ethernet17.
Proceed to Step 7.

### Step 7 — L2 / L1 integrity on the implicated port

Goal: is the port physically degraded?

Queries:

    1e9 * rate(fabric_in_crc_errors_total{
      switch="leaf-rail3-07", port="Ethernet17"
    }[1m]) / rate(fabric_in_frames_total{
      switch="leaf-rail3-07", port="Ethernet17"
    }[1m])

    rate(fabric_symbol_errors_total{
      switch="leaf-rail3-07", port="Ethernet17"
    }[1m])

    rate(fabric_fec_corrected_total{
      switch="leaf-rail3-07", port="Ethernet17"
    }[1m])

    fabric_fec_uncorrectable_total{
      switch="leaf-rail3-07", port="Ethernet17"
    }

    changes(fabric_oper_status{
      switch="leaf-rail3-07", port="Ethernet17"
    }[30m])

Evidence:
- CRC rate: 35 per 10⁹ frames. Catalogue critical: > 10. **Critical.**
- Symbol errors: ~10⁻⁸. Catalogue critical: > 10⁻⁹. **Critical.**
- FEC corrected: 100× baseline. Not alarming on its own; concerning
  as a trend.
- FEC uncorrectable: 5 events in 30 min. **Dropped frames.**
- Link flaps: 0. Port has not yet gone down.

Snapshot: snapshots/step7-l1-l2.png.

Conclusion: port is **about to fail**. Optic or cable is degrading;
FEC is correcting but near exhaustion; the observed PFC-hot state is
the downstream effect of retransmits at the NIC producing incast.
The straggler at rank 173 is the end-to-end manifestation of a
dying optic on leaf-rail3-07 Ethernet17. Proceed to Step 8.

### Step 8 — Action and verification

Goal: remediate and verify return to baseline.

Action taken: drained traffic off leaf-rail3-07 Ethernet17 with
Spectrum-X's graceful port disable (`nv action turn off interface
swp17` — <!-- needs-research: confirm exact NVUE verb for your
NOS release -->). AR reroutes traffic on rail 3 around the disabled
port; NCCL ring reshapes within one collective window.

Verification queries (ran at T + 2 min, T + 5 min, T + 10 min):

    coll_allreduce_rank_latency_seconds{
      comm="train-mix8x7b-v3-world", rank="173"
    }

    histogram_quantile(0.99,
      sum by (le) (
        rate(coll_allreduce_latency_seconds_bucket{
          comm="train-mix8x7b-v3-world", msg_bucket="1GB"
        }[5m])
      )
    )

Evidence:
- T + 2 min: rank 173 latency back to 55 ms band.
- T + 5 min: fabric-wide p99 back to 55 ms.
- T + 10 min: step-time back to baseline, verified with job
  monitoring.

Snapshot: snapshots/step8-recovery.png.

Follow-up: replacement of the optic on leaf-rail3-07 Ethernet17
scheduled via the datacenter-facility-engineer queue; port kept
drained until replacement completes; post-replacement verification
procedure attached to the change ticket.

## Section 3 — Root-cause statement

Rank 173, which runs on host dgx-22 GPU 5 NIC mlx5_3, attaches to
port Ethernet17 of leaf-rail3-07 on rail 3. Port Ethernet17 is in
a PFC-hot + CRC + FEC-near-exhaustion state caused by a degrading
optic (or cable) at the host-to-leaf fiber. The physical-layer
degradation produced NIC-side retransmits, which drove incast on
the attached port, which produced PFC pause bursts, which produced
the per-rank collective stall. Action taken: drain traffic off
Ethernet17 via Spectrum-X graceful port disable; schedule optic
replacement; retain the port drain until replacement completes.

## Section 4 — Action and verification

See Step 8 above.
- Action: graceful port disable + optic replacement ticket.
- Verified return: SLI 5.1 (NCCL tail) back to normal band within
  10 minutes; SLI 1.3, 1.4, 2.1 on the implicated port returned to
  normal as traffic shifted off.
- Snapshots retained: step1, step2, step5, step7, step8
  (see snapshots/).

## Section 5 — Retrospective

What the catalogue got right. SLI 5.1 (NCCL tail latency) was the
first-visible signal and matched the SRE page symptom exactly. The
catalogue's per-rank label let Step 2 run as a single `topk`
query; without the (rank, host, nic) labels enforced by the common-
label schema, Step 3 would have been a manual scheduler-file
lookup. SLI 1.3 (CRC rate) was the one that unambiguously
pointed to a device: 35 per 10⁹ frames is well into the critical
band, and the FEC uncorrectable count (5 events / 30 min) corroborated.

What the catalogue missed. The symptom profile — PFC-hot driven by
upstream NIC retransmits — is diagnosable from the catalogue, but
there is no single SLI that says "NIC is retransmitting a lot."
Both `np_cnp_sent` and `rp_cnp_handled` were useful but required
reading two series together. A derived SLI
`fabric.host.nic_retransmit_rate` (sum of CQE errors and NIC
hw_counters that reflect retransmits) would have made Step 4
one query instead of two. Proposal added to the catalogue backlog
as a v1.1.0 entry.

What the dashboard made easy / hard. Shared time cursor across the
end-to-end, host, transport, and L1/L2 panels was essential; all
eight steps were done on one dashboard. The hardest click was the
Step 6 topk — Grafana's current repeating-panel UX required a
manual variable change on `$leaf` to re-scope the query. A
drill-down link from the "per-port heatmap" panel to the "topk
within this leaf" panel would have saved one context switch.

Pipeline-liveness. No pipeline fell behind during the incident.
`up{job="ufm-telemetry"}` and `up{job="netq-remote-write-receiver"}`
both at 1 throughout; freshness < 2× sample rate on every series
used. Good outcome.

One concrete improvement. Add `fabric.host.nic_retransmit_rate`
to the catalogue as described above, and add a drill-down link
from the per-port heatmap panel to the per-leaf topk panel. Both
items filed; both estimated at < 1 engineer-day. Combined, they
would shorten the next identical incident from ~12 minutes to
~8 minutes.

## Section 6 — SRE handoff

```
From the fabric team contribution to the post-mortem:
- SLIs that crossed threshold (in order):
    SLI 5.1 (NCCL AllReduce tail, 2× baseline)
    SLI 2.1 (PFC pause duration prio 3, 1.2 s/min)
    SLI 2.2 (ECN marked ratio, 20%)
    SLI 1.3 (CRC rate per 1e9 frames, 35)
    SLI 1.4 (FEC uncorrectable, 5 events / 30 min)
- Correlation protocol used: mod-109 Chapter 6 steps 1–8,
  elapsed 12:00
- Root cause device: leaf-rail3-07 port Ethernet17 (degrading
  optic on host-to-leaf link; replacement scheduled)
- Root cause class: physical layer
- Proposed catalogue change: add SLI
  fabric.host.nic_retransmit_rate (Family 6)
- Proposed pipeline change: add drill-down link from per-port
  heatmap panel to per-leaf topk panel (Grafana dashboard
  automation)
- Links:
    dashboard snapshot: <grafana/.../snapshot/XYZ123>
    PromQL permalinks: snapshots/promql-permalinks.md
```

End of fabric-team contribution.
```

### Supporting artefacts

- `snapshots/` — one PNG or JSON panel export per cited step; filenames match the references in the walk (`step1-allreduce-p99.png`, etc.).
- `queries.md` — the eight PromQL queries from the walk consolidated in one file for quick reference by the next on-call rotation.
- Optional `traces/generate.py` — Python script that writes a 1-hour Prometheus-format snapshot into which a port-degradation pathology has been planted, so the exercise is reproducible without a real incident. Pseudocode skeleton:

```python
# traces/generate.py — synthesise a 1-hour trace with a planted
# optic-degradation pathology on leaf-rail3-07 port Ethernet17.
#
# Produces Prometheus-format .prom files per scrape; use `promtool
# tsdb create-blocks-from` on OpenMetrics output (requires a recent
# Prometheus release) to assemble into a TSDB tarball.
#
# Knobs:
#   - BASELINE_P99_MS:    55
#   - PATHOLOGY_START:    02:15 UTC
#   - PATHOLOGY_P99_MS:   101
#   - PATHOLOGY_PORT:     leaf-rail3-07/Ethernet17
#
# For each 1-second bin, emit:
#   coll_allreduce_latency_seconds_bucket{...}
#   coll_allreduce_rank_latency_seconds{...,rank="173"}  # stretched
#   fabric_pfc_pause_duration_ns_total{...,port="Ethernet17"}
#   fabric_in_crc_errors_total{...,port="Ethernet17"}
#   fabric_fec_uncorrectable_total{...,port="Ethernet17"}
#
# All other ports/ranks: emit baseline values with small noise.
```

## 3. Validation steps

1. **All eight steps present.** Grep `incident-walk.md` for `### Step 1` through `### Step 8`. Every step must have a Query / Evidence / Conclusion triplet.
2. **PromQL verbatim.** Each step's query is a code block, not prose. A reader must be able to copy-paste it into Prometheus.
3. **Root cause is device-specific.** Section 3 names a switch, a port, and an action. Generic "the fabric is congested" is a fail.
4. **Retrospective answers all five prompts.** Catalogue-hits, catalogue-gaps, dashboard ergonomics, pipeline-liveness, one concrete improvement — all present.
5. **SRE handoff follows the Chapter 7 template.** The code-fenced block names SLIs in order, correlation-protocol elapsed time, root-cause device, root-cause class, proposed catalogue/pipeline changes, and links.
6. **Snapshots exist.** The referenced files in `snapshots/` are present (or marked `needs-research` if the attempt was done without Grafana).
7. **Word count.** 1,500–3,000 words excluding PromQL and tables. `wc -w incident-walk.md` minus the code-block token count should fall in-band.
8. **Dashboard liveness.** If the exercise used a real or synthesised Grafana, confirm that the snapshot URLs resolve for the SRE peer at the moment of handoff.

## 4. Rubric or review checklist

| Dimension | Weight | Pass bar |
|---|---|---|
| Section 1 context block | 5% | Incident identity, scope, pager chain, one-sentence symptom |
| Step 1 — symptom confirmation | 10% | PromQL + numbers; tail vs median profile named |
| Step 2 — straggler identification | 10% | Rank identified; query uses per-rank series |
| Step 3 — rank-to-device mapping | 5% | Host, GPU, NIC named; mapping source cited |
| Step 4 — host-side ruling | 10% | DCGM and NIC SLIs queried; ruling explicit |
| Step 5 — L3 transport | 10% | All of PFC, ECN, discards, watchdog queried; thresholds cited |
| Step 6 — blast-radius scope | 10% | `topk` or equivalent; outcome explicit (one port vs many) |
| Step 7 — L1/L2 integrity | 10% | CRC, symbol, FEC corrected + uncorrectable queried; interpretation |
| Step 8 — action + verify | 5% | Action named; verification queries run and documented |
| Root-cause statement | 5% | Device-specific, with mechanism |
| Retrospective (5 prompts) | 10% | All 5 answered; one concrete improvement named |
| SRE handoff block | 5% | Template exact; SLI list ordered by cross-threshold time |
| PromQL verbatim + snapshots | 5% | Every claim backed by query text and snapshot reference |

Fail bar: skipped step, generic root cause, missing retrospective, or template-free SRE handoff.

## 5. Common mistakes

- **Skipping Step 6 (blast-radius scoping).** It feels redundant after Step 5's leaf-port breach, but without it the walk has not actually ruled out a leaf-wide or spine-wide cause. Chapter 6 lists it as a step for exactly this reason.
- **Jumping from Step 2 (rank) to Step 7 (optic) on a hunch.** Even if the hunch is right, the walk must document the intervening steps to produce a reusable protocol. The retrospective can note the shortcut.
- **"Elevated" instead of numbers.** Every piece of evidence must be a value. "PFC was elevated" is prose; "PFC pause duration = 1.2 s / minute on priority 3" is evidence.
- **Pivoting on IP, not rank.** The common-label schema's `rank` label is the stable identifier across job restarts. Step 3's mapping must come from the scheduler artefact, keyed on rank.
- **Root cause as "congestion."** Congestion is the symptom at L3. The root cause is one layer deeper (the degrading optic). The statement must name the physical device.
- **Retrospective without a proposal.** "The catalogue worked" is a sentence but not a retrospective. Chapter 7's feedback loop requires each incident to generate at least one proposal or an explicit "no change needed, here's why."
- **SRE-handoff written as prose.** The template is a code-fenced block for a reason — SRE tooling scrapes those blocks for the SLI list and the proposed-change bullet. Converting to prose breaks the integration.
- **No pipeline-liveness check.** Even if the pipeline was healthy, the retrospective must say so — Chapter 7 failure mode #2 is the "silent SLO on a dead pipeline," and the post-mortem contribution is the audit.
- **No snapshot URLs.** The SRE post-mortem needs reproducible evidence. If the attempt was done without Grafana, `snapshots/` files can be PNGs of panels; without any evidence artefact the post-mortem is not credible.

## 6. References

- Module material — `lessons/mod-109-fabric-observability-and-telemetry/02-the-ai-fabric-sli-catalogue.md` (the SLIs invoked step by step), `.../06-cross-layer-correlation-nccl-to-port.md` (the eight-step protocol this walk instantiates), `.../07-boundary-with-ai-infra-sre.md` (SRE-handoff template).
- NCCL profiling plugin README — <http://web.archive.org/web/20251221195340/http://web.archive.org/web/20251221195340/https://github.com/NVIDIA/nccl/tree/master/ext-profiler>.
- PyTorch Flight Recorder (`TORCH_NCCL_DUMP_ON_TIMEOUT`) — <https://pytorch.org/docs/stable/distributed.html>.
- Google SRE Book, Chapter 12 "Effective Troubleshooting" (structured-reduction framework) — <https://sre.google/sre-book/effective-troubleshooting/>.
- NVIDIA, *UFM Enterprise Documentation* — <https://docs.nvidia.com/networking/display/ufmenterpriseumlatest/>.
- Prometheus querying documentation (PromQL `topk`, `rate`, `changes`, `histogram_quantile`) — <https://prometheus.io/docs/prometheus/latest/querying/functions/>.
