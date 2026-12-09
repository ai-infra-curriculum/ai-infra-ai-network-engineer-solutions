# exercise-04 — P4 / INT Flow-Telemetry Primer — Reference Solution

Reference implementation for the [exercise-04 brief](../../../lessons/mod-109-fabric-observability-and-telemetry/exercises/exercise-04-p4-int-flow-telemetry-primer.md). This is a *design memo*, not a deployment: the deliverable is a one- to two-page decision document that a vendor-engagement meeting could consume.

## 1. Solution overview

The exercise forces three engineering judgements:

1. **Which subset of INT v2.1 metadata actually answers the straggler-attribution question** that per-port counters cannot. Section 2 of the memo picks fields and defends each.
2. **What the overhead, ingestion, and retention cost** of running that subset at a defensible sampling rate on a 400 Gb/s per-rail Spectrum-X (or Tofino) fabric. Sections 3 and 4 do the arithmetic.
3. **Whether WJH-style drop-attribution alone is sufficient**, or whether full INT on at least the compute spine is justified. Section 5 is the explicit call; Section 6 tables the trade.

The reference solution lands on **"start with WJH, promote to INT on the compute spine if the unexplained-residual outlier rate exceeds a threshold."** This posture is conservative — it defers hardware and engineering investment until the per-port + WJH reduction has been exhausted — and it names the one piece of evidence that would trigger escalation.

Deliverable: `exercise-04/int-design-memo.md` at ~1.5 pages, 11 pt. Everything beyond the memo (P4 sketch, DPU sink feasibility, UEC reference) is a stretch artifact.

## 2. Worked answer or implementation

Full memo text. Length target: 1.5 pages at 11 pt body.

```markdown
# INT-based Straggler Attribution — Design Memo

- Author: ai-network-engineer
- Audience: platform lead, procurement
- Status: v0.1 for vendor-engagement discussion
- Date: 2026-12-08

## 1. Problem framing

Per-port SLIs resolve to "which port is hot." Per-collective NCCL
telemetry resolves to "which rank is slow." The gap: when the slow
rank's path crosses N > 1 congested hops but no single hop is over
the per-port threshold, the correlation walk from mod-109 Chapter 6
runs out of evidence at Step 5. This memo proposes augmenting the
Chapter 2 catalogue's SLI 5.1 (NCCL tail latency) with per-hop
in-network telemetry for the specific unresolved case.

## 2. INT metadata field selection

Reference: In-band Network Telemetry (INT) specification v2.1,
P4.org <https://p4.org/p4-spec/docs/INT_v2_1.pdf>, Section 3
(metadata catalogue).

| INT field | Question it answers in the Chapter 6 walk |
|---|---|
| Hop latency | "Is the elapsed time at a specific hop above its baseline?" (directly attributes tail to a hop) |
| Egress port | "Which output port on this switch did the packet take?" (the device-level root cause) |
| Queue ID + queue depth at dequeue | "Was the packet stuck behind a deep queue?" (confirms the hop is in congestion, not clean pass-through) |
| Egress timestamp | "When did the packet actually leave this hop?" (joins to collective event stream) |
| Drop reason (WJH-style, mirror-on-event) | "If a packet was dropped, why?" (fills SLI 3.1 blind spot — the mirrored header carries the drop reason, not just a counter bump) |

Deliberately omitted: ingress timestamp (INT-MD); the pod does not
have a fabric-wide PTP guarantee tight enough to make per-hop
ingress timestamps joinable across switches without additional
trust in the clock distribution.  <!-- needs-research: confirm the
pod's PTP boundary accuracy against the Spectrum-X deployment guide
before relaxing this. -->

## 3. Switch-side plan

- **Mode:** INT-XD (embedded over existing packets) on the compute
  spine ONLY. Alternative: vendor-specific WJH-style mirror-on-event
  mode on all compute leaves and spines. Reference solution proposes
  the WJH-style mode first (see Section 5).
- **Sampling strategy:** 1-in-N random sampling at N = 1024 on
  INT-XD; drop-only mirror on WJH (every drop is a report, pass-
  throughs produce none).
- **Pipeline impact:** INT consumes stages on the ASIC pipeline;
  exact count is vendor-specific.  <!-- needs-research: cite the
  Tofino reference spec for pipeline-stage cost of INT-MD and the
  Spectrum-X WJH documentation for its stage cost. -->
- **Header overhead budget:**
  - Per-hop INT-MD header: ~8–16 B depending on fields selected.
  - Hops on this pod: 5 (NIC → leaf → spine → leaf → NIC).
  - Total per-packet: 40–80 B.
  - On 1 KB NCCL message chunks: ~4–8 % bandwidth tax.
  - On 64 KB NCCL chunks: ~0.06–0.12 % — negligible.
  - NCCL collective payloads trend large; the fabric-wide average
    cost is closer to the low end.

## 4. Collector-side plan

- **Ingestion rate.** At 1-in-1024 sampling on a 400 Gb/s per-rail
  fabric:
  - ~125 Mpps per rail at 1 KB average.
  - At 1-in-1024, ~120k reports/s per rail.
  - 8 rails × 120k = 960k reports/s fabric-wide.
- **Report size.** ~128 B per report (5 hops × ~20 B hop record +
  header + flow-identity tuple). 960k × 128 B ≈ 120 MB/s ≈ 1 Gb/s
  of ingestion to the collector.  Single-node ClickHouse territory,
  not Kafka-cluster territory.
- **Target substrate.** ClickHouse single-node for v1; migrate to a
  BlueField-3 DPU-hosted sink only if we outgrow ClickHouse.  Native
  INT appliance alternatives exist but tie the fabric to one vendor's
  roadmap.  <!-- needs-research: compare NVIDIA Air / INT appliance
  pricing against ClickHouse engineering cost before committing. -->
- **Retention.** 7 days of INT reports: 120 MB/s × 86400 × 7 ≈ 72 TB
  raw. With ClickHouse's typical 5–10× compression on this shape,
  ~8–15 TB on disk.
- **Query path.** On-call engineer identifies a slow rank from
  mod-109 Chapter 6 Step 2; ClickHouse query joined on (`src_nic`,
  time-window) returns per-hop breakdown in < 10 s. Grafana
  ClickHouse plugin surfaces the trace inline with the catalogue
  dashboard.

## 5. Alternative — WJH-only

NVIDIA Spectrum-X's "What Just Happened" (WJH) is a drop-focused
subset of INT: mirror-on-event with reason codes, not per-packet
metadata. Documented in the NVIDIA Cumulus Linux / NVUE
documentation.  <!-- needs-research: cite the specific WJH
documentation URL and version from docs.nvidia.com. -->

Does WJH close the Section 1 gap?

- **Yes** for cases where the slow rank's path has at least one
  drop or mirror-worthy event. WJH tells you the reason and the
  mirrored packet header; combined with the Chapter 6 per-port
  reduction, this usually attributes the hop.
- **No** for cases where the fabric is silently congested (queueing
  delay without drops). WJH does not report queue depth.

Recommendation: deploy WJH first. Measure how much of the
unexplained-outlier residual it eliminates. Only if the residual
persists above a defensible threshold (see Section 7) promote to
full INT on the compute spine.

## 6. Cost / coverage table

| Scope | Hardware cost | Engineering cost | Coverage of straggler cases |
|---|---|---|---|
| WJH only, existing Spectrum-X | ~0 (feature already present on supported SKUs) | ~1 engineer-week (collector + Grafana panel) | Drops, mirror events, drop-reason attribution |
| INT-XD on compute spine only | Vendor dependent  <!-- needs-research: ASIC generation + firmware tier --> | ~1 engineer-quarter (sink engineering, catalogue integration) | Spine-side per-hop latency and queue depth; drop+queue combo cases |
| INT-MD fabric-wide | Vendor dependent × N leaves  <!-- needs-research --> | ~2 engineer-quarters | Full path per-hop attribution; most expensive but most complete |

## 7. Recommendation

Start with WJH-only. Measure the residual: after a 30-day burn-in
with WJH in the correlation dashboard, what fraction of mod-109
Chapter 6 investigations that identified a slow rank (Step 2) fail
to attribute to a device by the end of Step 7? If that residual
exceeds 15 %, open the vendor engagement for INT-XD on the compute
spine on the next pod generation.  Re-evaluate at the next quarterly
catalogue review.

The one piece of evidence required before signing off on the next
tier: a per-pod monthly report of "Chapter 6 walks terminated
without device-level attribution," counted and categorised by
symptom class.
```

Optional stretches (not required; include if time permits):

- `p4-sketch.p4` — 30–50 lines of P4-16 showing how an egress pipeline would push an `int_hdr` entry. See `references.md` for the P4-16 spec URL. The sketch does not have to compile; the goal is to show that the memo author has followed one in the P4 language.
- `references.md` if the citations outgrow Section 7.

## 3. Validation steps

1. **Memo length.** Word count ≤ 2 pages at 11 pt body; aim for 1.5 pages.
2. **Section coverage.** Grep headings: Sections 1 through 7 all present; Section 2 contains an explicit field list with "what-question-it-answers" for each.
3. **Overhead arithmetic.** Verify the hop-overhead calculation by hand: 5 hops × 8 B minimum = 40 B, 5 × 16 B maximum = 80 B. On 1 KB payloads, 40/1024 ≈ 3.9%; on 64 KB, 40/65536 ≈ 0.06%. Numbers in the memo must match.
4. **Ingestion arithmetic.** 400 Gb/s / 8 b / 1024 B ≈ 48.8 Mpps at 1 KB, or 125 Mpps if including small-packet mix. 125 Mpps / 1024 ≈ 120k reports/s per rail. 8 rails ≈ 960k/s. The memo's numbers must match this ballpark.
5. **Primary citations.** The memo cites the INT v2.1 spec by URL at least once; cites the P4-16 spec at least once if a sketch is included; cites the NVIDIA WJH documentation (even if marked `needs-research`); cites the module's Chapter 2 and Chapter 6 for the correlation-walk hook.
6. **Decision clarity.** Section 5 contains a yes/no on WJH sufficiency. Section 7 contains a recommendation with an explicit re-evaluation trigger (e.g. "15% residual").
7. **`needs-research` markers.** Every vendor-specific cost or configuration number that is not sourced from a primary document is marked. No invented pipeline-stage counts or dollar amounts.

## 4. Rubric or review checklist

| Dimension | Weight | Pass bar |
|---|---|---|
| Section 1 — problem framing | 10% | Named the Chapter 6 step the memo augments; linked to SLI 5.1 |
| Section 2 — INT field selection | 20% | At least 4 fields; each with a question-it-answers line |
| Section 3 — switch-side plan | 15% | Mode + sampling + overhead arithmetic (numbers) |
| Section 4 — collector plan | 15% | Ingestion rate + retention size + query path |
| Section 5 — WJH alternative | 15% | Explicit yes/no + defence |
| Section 6 — cost/coverage table | 10% | Three rows; distinguishable; `needs-research` for unknowns |
| Section 7 — recommendation | 10% | Specific; names re-evaluation trigger |
| Length + primary sources | 5% | ≤ 2 pages; INT v2.1 + WJH cited by URL |

Fail bar: fabricated pipeline-stage counts, missing arithmetic in either overhead or ingestion section, or no explicit WJH decision.

## 5. Common mistakes

- **Treating the exercise as a deployment, not a memo.** This exercise does not deploy INT. The deliverable is the design document a vendor meeting can consume.
- **Inventing vendor pipeline-stage counts.** The exact stage cost of INT on a given ASIC family is vendor documentation; if not verified, mark `needs-research`. A fabricated number destroys the memo's credibility in the vendor meeting.
- **Specifying INT-MD without checking PTP boundary accuracy.** INT-MD ingress timestamps are only useful if the fabric's PTP boundary clock sync is tight enough that per-hop deltas are meaningful. Without that evidence, propose INT-XD or restrict to hop-latency only.
- **Choosing every INT field.** Field selection is itself an engineering judgement. More fields = larger per-hop record = higher overhead + higher ingestion rate. Pick the minimum set that answers the Section 1 gap.
- **Sampling at every-packet.** Every-packet INT on 125 Mpps per rail is 125M reports/s per rail — one TB/s of ingest fabric-wide. Unaffordable. The memo must propose a sampling rate and justify it.
- **Skipping the WJH alternative.** Chapter 2 of the memo brief is explicit: evaluate WJH-only before committing to full INT. Recommendations that bypass this are incomplete.
- **No re-evaluation trigger.** "Start with WJH" is not a recommendation; "Start with WJH, escalate to INT-XD if residual > 15% over 30 days" is. Without a trigger, the memo cannot be audited later.
- **Secondary summaries without primary.** A vendor blog post is not a primary source for the INT spec. Cite p4.org for INT and the vendor documentation for WJH.

## 6. References

- Module material — `lessons/mod-109-fabric-observability-and-telemetry/05-flow-telemetry-sflow-ipfix-int-p4.md` (INT / P4 primer), `.../06-cross-layer-correlation-nccl-to-port.md` (Chapter 6 walk the memo augments), `.../02-the-ai-fabric-sli-catalogue.md` (SLI 5.1 context).
- *In-band Network Telemetry (INT) specification v2.1*, P4.org — <https://p4.org/p4-spec/docs/INT_v2_1.pdf>.
- *P4-16 Language Specification v1.2.4* — <https://p4.org/p4-spec/docs/P4-16-v1.2.4-spec.html>.
- NVIDIA, *Cumulus Linux "What Just Happened" (WJH)* documentation — <https://docs.nvidia.com/networking-ethernet-software/cumulus-linux/Monitoring-and-Troubleshooting/Network-Troubleshooting/Mellanox-WJH/> (unversioned URL tracks the current Cumulus Linux release).
- Ultra Ethernet Consortium, *Ultra Ethernet Specification* (see the consortium's technical publications page for the current release and telemetry-related sections) — <https://ultraethernet.org/technical-publications/>.
- Google SRE Book, Chapter 12 "Effective Troubleshooting" (the reduction framework the memo augments) — <https://sre.google/sre-book/effective-troubleshooting/>.
