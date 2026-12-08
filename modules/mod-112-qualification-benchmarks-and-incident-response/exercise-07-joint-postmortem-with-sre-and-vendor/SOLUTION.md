# exercise-07 — Joint Postmortem With SRE and Vendor · Reference Solution

## 1. Solution overview

Most AI-pod incidents cross organisational boundaries: an outage that
looked like a fabric fault ends up with the schedule team (dataloader
stalls), the storage team (checkpoint I/O), a GPU vendor (driver XID),
and a switch vendor (PFC storm) all contributing. A single-team
postmortem produces a single-team explanation and the next incident
looks the same because the cross-boundary mechanism was never named.

This exercise is the design of a *joint* postmortem — one meeting, one
document, one set of action items, co-owned by SRE, the fabric team,
and at least one external vendor. The output is a template plus a
process that keeps these artefacts comparable incident-to-incident so a
pod operations team can learn from them in aggregate.

The design borrows from well-established blameless-postmortem practice
(the public references in §6 cover the ground). Nothing in this
solution is novel; the contribution is the *AI-pod-specific* spine
that keeps the fabric-side evidence, vendor-side evidence, and
workload-side evidence rigorously joined.

## 2. Implementation

### 2.1 Preconditions

A joint postmortem works only if these are already in place:

- **Blameless norms.** The written culture document must explicitly
  disallow attributing cause to a named individual. Google SRE's
  postmortem culture doc is the canonical reference and is listed in
  §6.
- **Timeline source of truth.** Every participant must commit to one
  wall-clock timeline (UTC); each team's internal time (local,
  switch-OS, vendor appliance) is reconciled to UTC before the
  meeting.
- **Evidence under NDA.** When a vendor participates, the evidence
  pack may contain switch logs, firmware traces, or support-bundle
  files that are subject to an NDA. The postmortem document needs an
  "evidence, under NDA" section and a "public summary" section so the
  non-confidential half can circulate.
- **Access.** Vendor engineers can read the fabric telemetry (at
  minimum the agreed subset); the fabric team can read the vendor
  support bundle. Negotiating this during the meeting wastes the
  meeting.

### 2.2 Timing

Fire the joint postmortem on these triggers:

- Any Sev-1 or Sev-2 incident on the pod.
- Any incident whose evidence crosses ≥ 2 teams, even at Sev-3 (a
  training stall rooted in a dataloader + NCCL interaction, for
  example).
- Any customer-visible fabric fault.
- Any vendor-attributed cause (an XID attributed to the GPU vendor, a
  PFC storm attributed to the switch vendor): the vendor must be in
  the room, not CC'd later.

Timing targets:

- Hold the meeting within 5 business days of resolution; later than
  that and evidence rots (logs expire, memories drift, people on-call
  elsewhere).
- Freeze evidence within 24 hours of resolution, before logs rotate
  out of the standard retention windows. Fabric counters usually
  rotate at 7 days; vendor support bundles have vendor-specific
  retention; freeze them both to a shared archive.

### 2.3 Participants and roles

| Role | Who | Responsibility in the meeting |
|---|---|---|
| **Scribe** | On-call SRE (not the person on-call during the incident) | Owns the document; facilitates note-taking; publishes. |
| **Facilitator** | Senior engineer not from any contributing team | Keeps the discussion blameless; enforces the agenda. |
| **Incident commander** | Whoever ran the incident response | Reconstructs the timeline from their notes. |
| **Fabric engineer** | Owns the pod's network | Walks the fabric evidence (counters, UFM/telemetry). |
| **Compute / scheduler engineer** | Owns Slurm/K8s + workload scheduling | Walks the workload-side evidence (job state, launcher logs). |
| **Storage engineer** | Owns the shared filesystem | If storage touched the incident. |
| **Vendor engineer** | GPU vendor and/or switch vendor | Walks the vendor-side evidence; owns vendor-visible action items. |
| **ML owner** | A model/platform engineer representing the users | Confirms user impact; owns workload-side action items. |
| **Observer** | Anyone else learning the format | Non-speaking; learning only. |

Facilitator and scribe must be separate from the contributing teams.
That is the structural guard against the meeting descending into
"this was your team's fault".

### 2.4 Meeting agenda (strict order)

1. **5 min — framing.** Facilitator restates blameless norms, the
   agenda, and the deliverable. The facilitator reads the first
   sentence aloud, every time: "The person who [changed X / ran Y /
   paged Z] did the best anyone could with the information
   available."
2. **10 min — timeline walk.** Scribe shares the committed UTC
   timeline. Participants add / correct lines. No cause claims yet;
   this is strictly chronological.
3. **15 min — evidence walk.** Each team walks its evidence against
   the timeline. Fabric engineer first (counter signals,
   telemetry), then compute (workload state), then storage, then
   vendor. Each piece of evidence is pinned to a timestamp on the
   timeline.
4. **15 min — contributing-factor identification.** The group names
   the contributing factors (plural, usually ≥ 3), *not* a single
   root cause. The "5 whys" method is a starting point but
   insufficient on its own at this layer — AI-pod incidents routinely
   have several concurrent contributing factors.
5. **10 min — action items.** For each contributing factor, at
   least one action item with an **owner** (named person, not team)
   and a **due date**. Action items with team-level owners rot.
6. **5 min — public-vs-NDA split.** Facilitator confirms which
   evidence stays NDA-only and which can go into the public summary.

Ninety minutes total; any longer and it is not a joint postmortem,
it is an ongoing investigation that produced a meeting.

### 2.5 Document template

The written artefact lives at a stable, searchable location
(`postmortems/<yyyy>/<incident-id>.md`). Required sections:

```markdown
# <Incident title>

- Severity: <Sev-1 / Sev-2 / Sev-3>
- Status: <RESOLVED | WATCH>
- Date/time: <UTC start> → <UTC end>   (duration <h>)
- Incident ID: <ticket URL>
- Impact: <who / what / how much — one line>
- Authors: <scribe>, <incident commander>

## 1. Summary

<Three-to-five sentences. Public-safe. Names the workload, the
observable effect, the top contributing factors, and the remediation.>

## 2. Impact

- Users affected: <...>
- Jobs affected: <count, scale, time lost>
- Customer commitments: <any SLA breach>
- Dollar / GPU-hour cost: <order-of-magnitude estimate>

## 3. Timeline (UTC)

| Time (UTC) | Event | Source | Owner |
|---|---|---|---|
| ... | First NCCL watchdog timeout observed | PyTorch log, rank 184 | ML team |
| ... | Fabric engineer paged | PagerDuty | fabric |
| ... | ... | ... | ... |

## 4. Evidence

### 4.1 Fabric
- Counters: <paths to frozen captures>
- Topology at the time: <path>
- UFM / streaming-telemetry snapshots: <path>

### 4.2 Workload
- Scheduler logs: <path>
- NCCL debug logs: <path>
- Flight-recorder dumps: <path>
- Per-rank Python stacks: <path>

### 4.3 Vendor (may be NDA)
- GPU vendor support bundle: <path, NDA>
- Switch vendor tech-support file: <path, NDA>
- Driver / firmware versions in effect: <...>

## 5. Contributing factors

1. **<Factor 1>.** <2-3 sentences, including which evidence
   supports it and which timeline event it maps to.>
2. **<Factor 2>.** <same>
3. **<Factor 3>.** <same>

## 6. What went well

- <2-3 bullets.>

## 7. What went poorly

- <2-3 bullets. Not individuals.>

## 8. Action items

| ID | Action | Owner | Due | Status |
|---|---|---|---|---|
| AI-1 | Add 1-Hz PFC telemetry on spines (per exercise-05) | <name> | <date> | open |
| AI-2 | NCCL flight-recorder enabled by default (per ex-04) | <name> | <date> | open |
| AI-3 | Vendor RMA on HCA mlx5_3 on gpu184 | <vendor rep> | <date> | open |
| AI-4 | Add alerts for PortRcvRemotePhysicalErrors trend | <name> | <date> | open |

## 9. Lessons for the burn-in protocol (exercise-01)

<Any lesson that must land back in burn-in or qualification.>

## 10. Public summary

<The paragraph safe to share outside NDA. Published to internal
engineering wiki + customer comms if customer-affecting.>
```

### 2.6 What makes this an *AI-pod* postmortem, not a generic one

Three deliberate differences from a generic SRE postmortem:

1. **Evidence pack is heavier.** Fabric counters at 1 Hz, flight-
   recorder dumps, vendor support bundles are all required artefacts
   for the evidence section. A postmortem without them cannot
   distinguish fabric from workload contribution and is an opinion.
2. **The vendor is in the meeting, not on an email thread.** AI pods
   have fewer vendors per site, with deeper contracts and more
   attribution ambiguity. Meeting-time participation changes
   incentives.
3. **Lessons feed back into burn-in and qualification.** Section 9 is
   the hook that keeps the exercise-01 protocol living. An incident
   that revealed an uncovered failure mode must *update burn-in*, not
   just a runbook. Burn-in that does not evolve with incidents
   stops catching anything new.

### 2.7 Running the system

A pod operations team running a few of these a quarter should keep:

- **An action-item tracker.** Action items from postmortems have the
  highest "written-but-never-done" rate of any engineering commitment.
  Carry them in the same tracker the on-call team sees daily; close
  them or formally cancel them.
- **An "incidents by contributing factor" table.** Across 20
  postmortems, are three-quarters citing the same two factors? That
  is a program-level signal, not an incident one.
- **A quarterly review.** The pod lead + fabric lead + SRE lead walk
  the quarter's postmortems and look for structural fixes (burn-in
  additions, telemetry gaps, chronic vendor issues).

### 2.8 Blameless practice, in detail

Specific moves that keep the meeting blameless:

- Use "the on-call" or "the engineer who paged" rather than names in
  the narrative sections. Names belong in the owner column, not the
  cause column.
- When evidence suggests a human error ("the oncall ran `ibportstate
  down` on the wrong port"), reframe as a systems question ("the
  CLI did not confirm which port would be disabled before executing
  — add a dry-run flag"). The action item lands on the system, not
  the human.
- If a participant uses a blameful phrasing, the facilitator stops
  the meeting and offers a blameless rephrase. Do this in the first
  five minutes once and the group self-corrects for the next hour.
- Keep the vendor engineer welcome. The vendor is here to help, not
  to be blamed; attribution to the vendor is a *technical finding*
  (firmware bug Y under condition Z), not a personal one.

## 3. Validation steps

A learner's postmortem artefact and process are validated by:

1. **Template coverage.** The document template includes all 10
   sections in §2.5; each section has a stated purpose and example
   content.
2. **Evidence completeness.** For a chosen past incident, the
   learner produces all three evidence sub-packs (fabric, workload,
   vendor). Missing packs are called out, not skipped.
3. **Timeline integrity.** Every event in the timeline is sourced to
   a log line or a telemetry point; no claim is unsourced.
4. **Blameless walkthrough.** A peer reads the document and finds no
   individual named in a cause context. Names appear only in the
   owner column or the authors list.
5. **Action items have named owners and due dates.** No team-level
   owners. No open-ended due dates.
6. **Feedback loop.** Section 9 identifies at least one change to
   the burn-in protocol (exercise-01) or the qualification sweep
   (exercise-02 / exercise-03) that comes from the incident.
7. **Public-vs-NDA split.** Both the full artefact and the public
   summary exist; the public summary says nothing that an NDA
   violation review would reject.
8. **Meeting discipline.** Agenda executed in ≤ 90 minutes with the
   roles filled. If the meeting takes three hours, the artefact is
   not a joint postmortem — it is an investigation plan.

### Tabletop exercise

For a complete learner deliverable, run the template against a
*synthetic* incident the group constructs. Suggested scenario:

> At T-0 a 128-node PyTorch training job's loss diverges. At T+15 the
> on-call ML engineer pages the fabric team. At T+45 the fabric team
> finds `PortRcvRemotePhysicalErrors` incrementing on one HCA on one
> node. At T+60 the GPU vendor is paged after `dcgmi diag` shows
> uncorrected ECC on the same node. At T+120 the node is drained and
> the job resumes from a prior checkpoint; the loss curve recovers.

Run through the agenda; produce the document; confirm the sections
are all populated and the artefact can be filed.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|---|---|---|
| Template includes all 10 required sections | 10% | Impact, timeline, evidence, contributing factors, action items, lessons, public summary all present. |
| Agenda names distinct scribe + facilitator + IC roles | 10% | And they are drawn from outside the contributing teams. |
| Vendor participation is mandatory on vendor-touching incidents | 10% | Explicit trigger rules. |
| Blameless phrasing enforced | 10% | Named worked example reframing a human-error finding as a systems fix. |
| Evidence pack covers fabric + workload + vendor | 10% | Each with named artefacts (counters, flight recorder, support bundle). |
| Timeline is UTC-normalised and sourced per entry | 10% | Every event has a `source` column. |
| Action items have named owners and due dates | 10% | Zero team-level owners, zero open-ended dates. |
| Feedback loop into burn-in / qualification | 10% | Section 9 populated with ≥ 1 entry. |
| Public-vs-NDA split explicit | 5% | Separate section, non-overlapping content. |
| Meeting fits within 90 minutes | 5% | Agenda item minutes sum to 60 base + 30 buffer. |
| References cite official SRE postmortem culture material | 10% | Links present. |

Pass bar: ≥ 70% total *and* blameless phrasing + action-item
ownership + feedback-loop into burn-in all scored. Those three
guarantee the artefact does the work the exercise is for.

## 5. Common mistakes

- **Writing the postmortem alone.** The whole point is cross-team
  attribution. A fabric-only write-up misses the workload
  contribution; a workload-only write-up blames "the fabric" without
  evidence.
- **Naming a single root cause.** AI-pod incidents routinely have
  three or four contributing factors (a slow rank plus a flapping
  port plus a misconfigured timeout plus a stale NCCL version).
  Writing one is expedient but wrong; next incident will cite
  factors you ignored.
- **Blame-shaped language in the narrative.** "The engineer should
  have …" sentences poison the next incident's meeting. Reframe
  every such sentence as a systems question or strike it.
- **Team-level action items.** "The fabric team will investigate"
  is not an action item. "By 2026-01-15, <name> will add a 1-Hz PFC
  counter alert" is.
- **Letting the meeting run two hours.** The agenda is a budget; if
  it overruns, the result is an investigation, not a postmortem.
  Schedule a follow-up for the open points and *close* the
  postmortem.
- **Running the postmortem without the vendor.** If the incident
  touched the vendor, running without them loops back to the same
  problem later; the vendor's version of the timeline and evidence
  needs to be in the same document.
- **Treating the document as internal-only.** Customer-affecting
  incidents need a public summary; writing it a month later is both
  less useful and less accurate. Draft it in §10 during the meeting.
- **Never revisiting burn-in / qualification.** If the postmortem
  doesn't feed back, the same uncovered failure mode will hit the
  next pod. Section 9 is the compounding mechanism.
- **Losing evidence to retention windows.** Fabric counter retention
  is often one week; freeze within 24 hours or the evidence is
  gone.
- **Merging contributing factors to look cleaner.** Each factor
  deserves its own action item. Merging them hides the factor that
  has no owner.

## 6. References

- Google SRE Book — "Postmortem Culture: Learning from Failure"
  (canonical blameless-postmortem reference):
  <https://sre.google/sre-book/postmortem-culture/>
- Google SRE Workbook — "Postmortem Culture" chapter (practical
  worksheet / template):
  <https://sre.google/workbook/postmortem-culture/>
- Google SRE — "Postmortem" chapter (shorter companion):
  <https://sre.google/sre-book/postmortem/>
- Etsy — "Debriefing Facilitation Guide" (Richard Cook, John Allspaw,
  Morgan Evans) — authoritative facilitation reference:
  <https://extfiles.etsy.com/DebriefingFacilitationGuide.pdf>
- John Allspaw — "Blameless PostMortems and a Just Culture" (the
  foundational essay for blameless postmortem norms):
  <https://www.etsy.com/codeascraft/blameless-postmortems/>
- NIST SP 800-61r3 (draft at time of writing) — "Computer Security
  Incident Handling Guide" (framework for incident-response process
  that the joint postmortem plugs into for security-touching
  incidents):
  <https://csrc.nist.gov/pubs/sp/800/61/r3/final>
- NVIDIA DCGM — diagnostic reference (artefact in §2.5 evidence
  pack):
  <https://docs.nvidia.com/datacenter/dcgm/latest/user-guide/dcgm-diagnostics.html>
- PagerDuty — Incident Response documentation (open reference on
  role structure during an incident; feeds the role list in
  §2.3):
  <https://response.pagerduty.com/>
- NIST AI Risk Management Framework — GOVERN function (postmortems
  as part of the organisational governance posture):
  <https://www.nist.gov/itl/ai-risk-management-framework>

<!-- Source-policy note: the module-level approved sources (OWASP ML
Top 10, MITRE ATLAS, NIST AI RMF) govern AI system risk; of those,
NIST AI RMF GOVERN is cited above as the governance anchor for
postmortems. The postmortem *practice* itself is governed by the
public SRE/postmortem literature (Google SRE Book, Etsy debrief
guide, Allspaw's foundational essay), which is the authoritative
source for blameless-postmortem methodology. -->
