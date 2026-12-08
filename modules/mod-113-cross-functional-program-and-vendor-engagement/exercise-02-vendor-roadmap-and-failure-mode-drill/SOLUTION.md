# exercise-02: Vendor Roadmap and Failure-Mode Drill — Solution

## 1. Solution overview

AI-fabric vendors ship frequently, often simultaneously, and
sometimes without coordination: a NIC firmware, a switch OS release,
a subnet-manager point fix, and a NCCL plug-in update can all land in
the same quarter and interact in ways the vendor's own test matrix
did not cover. Two practices keep a programme from being steered by
whichever release note arrived most recently:

1. A **vendor roadmap** — a living document mapping every fabric
   vendor's upcoming releases to the programme's qualification and
   adoption calendar.
2. A **failure-mode drill** — a scripted, scheduled exercise in which
   the team walks the vendor through one named failure mode on the
   fabric, confirms the vendor's answer matches current firmware
   behaviour, and captures the delta.

This exercise is a *design and facilitation* exercise. The learner's
deliverable is the roadmap template + the drill script + the
captured-findings template. The solution below gives one worked
reference for each, plus the rubric for grading a learner's
submission and the common failure modes for the drill itself.

The framing uses NIST AI RMF **Manage** (MANAGE-1 — "AI risks are
prioritised based on impact and likelihood") and **Map** (MAP-4 —
"Risks and benefits are mapped for all components of the AI system
including third-party software and data") so the drill ladders up to
an existing governance artefact instead of being a stand-alone ritual.

## 2. Worked artefacts — implementation

### 2.1 Vendor roadmap template (worked example)

The roadmap is a table that lists, per vendor, the release train the
programme tracks, the relevant upcoming versions, and the programme's
planned action. It lives in git next to the charter from exercise-01.

| Vendor | Component | Current pinned version | Next release (per vendor notes) | Expected date | Programme action | Owner | Status |
| --- | --- | --- | --- | --- | --- | --- | --- |
| NVIDIA | ConnectX-7 NIC firmware | 28.39.1002 | 28.41.xxxx | <!-- source-pending: vendor-specific firmware release date --> | Burn-in sweep at HW-lab before Pod-A1 rollout | Fabric Eng | Planned |
| NVIDIA | UFM subnet manager | 6.16.0 | 6.17.x | <!-- source-pending: vendor-specific release date --> | Test routing engine regression against SHARP-enabled run | Fabric Eng | Planned |
| NVIDIA | NCCL | 2.21.5 | 2.22 | <!-- source-pending: upstream release date --> | Re-run `nccl-tests` sweep (mod-112 ex-02) | Research-infra | Planned |
| NVIDIA | Cumulus Linux / NVUE | 5.9.x | 5.10 | <!-- source-pending: vendor-specific release date --> | Dry-run against staging switch; diff NVUE schema | Fabric Eng | Planned |
| SONiC community | SONiC-NOS | 202405 | 202411 | <!-- source-pending: upstream release date --> | Review breaking-changes section; dry-run config conversion | Fabric Eng | Planned |
| Arista / Broadcom | EOS on 7800R | <!-- source-pending: site-specific pin --> | <!-- source-pending: next release --> | <!-- source-pending --> | Sweep ECN/PFC defaults | Fabric Eng | Planned |
| OEM | GPU-server BIOS | <!-- source-pending: site-specific pin --> | <!-- source-pending: next release --> | <!-- source-pending --> | Compute team drives; fabric reviews PCIe/NUMA changes | Compute | Informational |
| Storage vendor | Storage-fabric NIC firmware | <!-- source-pending: site-specific pin --> | <!-- source-pending: next release --> | <!-- source-pending --> | Co-ordinate with storage team | Storage | Informational |

Design notes for the roadmap:

1. **Pin the current version by digest or by vendor's own version
   string.** Rows that say "latest" rot. A row must name what is on
   the floor today.
2. **Every row names an *owner* and a *programme action*.** A roadmap
   that lists releases but not what the programme intends to do with
   them is a feed, not a plan.
3. **"Informational" rows are allowed and valued.** Compute-side BIOS
   and storage-side NIC firmware are tracked by other teams but have
   fabric-visible side effects (PCIe lane renumbering, NUMA
   re-binding) so the fabric team needs an awareness row.
4. **Dates are the vendor's, not the programme's.** The programme's
   target adoption date is the *action*; keep them in different
   columns to avoid false precision.
5. **Factual gaps are marked `<!-- source-pending: ... -->`.** A
   roadmap is allowed to have unknowns; it is not allowed to invent
   them. Unknowns block auto-merge and are picked up by the audit.

### 2.2 Failure-mode drill — script template

The drill is a 60-minute, scheduled, cross-functional exercise. One
named failure mode, one vendor on the call, a timekeeper, and a
scribe. The script template:

```markdown
# Failure-mode drill: <mode name>

## 0. Metadata
- Date: <YYYY-MM-DD>
- Fabric team lead: <name>
- Vendor contact: <name, role>
- Scribe: <name>
- Related modules: mod-107 (congestion), mod-109 (telemetry),
  mod-112 (incident response)
- Approved sources used: NIST AI RMF MANAGE-1; vendor doc version <X>

## 1. Pre-read (sent 48 h in advance)
- Current fabric version baseline (from §2.1 roadmap row).
- Telemetry the team already has for this failure mode (what we can
  see), and what we cannot see yet.
- Any prior real occurrence in the fleet (ticket IDs, no
  speculation).

## 2. Failure mode under test
<One paragraph, precise. Example: "A leaf-tier link flaps every
~90 s on port 1/32 of leaf-04 in Pod-A1 due to marginal optic. NCCL
reports no error; a 128-rank all-reduce silently slows by ~12% for
15 min, then recovers.">

## 3. Current detection (what fires today?)
- Which alerts, if any, fire.
- Which counters move, and within what time window.
- Owner of each alert.

## 4. Scripted walk (live, 30 min)
Vendor-engineer-led walk of: expected counter behaviour, expected log
lines, firmware version behaviour differences, and known-good
mitigation.

Open questions are tracked in the scribe's notes with "Q#:" prefixes.

## 5. Observed deltas
Table of expected-vs-observed behaviour. One row per behaviour that
differs between what the vendor said and what the fleet is doing.

| # | Expected (per vendor) | Observed (per telemetry) | Severity | Owner | Follow-up |
| - | --- | --- | --- | --- | --- |

## 6. Decisions (recorded here, not elsewhere)
- Does the current firmware pin stay or move? Why.
- Is a telemetry gap owned and scheduled? By whom, by when.
- Is a vendor commitment taken? Linked ticket ID.

## 7. Follow-ups (each with owner + date)
- [ ] ...
```

Design notes:

1. **Pre-read is mandatory and dated.** A vendor coming in cold
   produces marketing. A vendor coming in with the current fleet
   baseline produces engineering.
2. **One failure mode per drill.** Trying to cover three in an hour
   produces a tour instead of a test.
3. **"Observed deltas" is the only part that justifies the drill.**
   If there are no deltas between vendor-stated and observed
   behaviour, record "no deltas" explicitly; blank boxes imply the
   team did not look.
4. **Decisions are recorded in the drill note, not in a follow-up
   ticket.** A drill whose outcomes live in ten different tickets
   cannot be reviewed later.
5. **Every follow-up has an owner and a date.** Follow-ups without
   owners are never done.

### 2.3 A worked drill (reference)

Failure mode: *silent collective slowdown from a marginal optic*
(borrowed from mod-112 ex-05 for shared context).

Expected walk from vendor:
- Marginal optic manifests as rising `rx_symbol_errors` (NIC side) and
  `IfInErrors` / `rx_crc_errors` (switch side) before link flap.
- UFM should raise a `warn` on `symbol_error_rate > threshold` before
  the flap — threshold is tunable in `opensm.conf`.
- NCCL does not retransmit; HCA does. A sudden drop in observed
  bandwidth on one rail without matching PFC pause suggests a port.

Observed deltas (illustrative, drill-captured):

| # | Expected | Observed | Severity | Owner | Follow-up |
| 1 | UFM warns on symbol-error threshold | UFM warns, but threshold defaulted to `1e-9` — too lax for Pod-A1 traffic | Medium | Fabric Eng | Lower threshold per vendor recommendation; capture via mod-109 |
| 2 | `ethtool -S` lists `rx_symbol_errors` | Shipped firmware 28.39.1002 lists `rx_pcs_symbol_err` instead; our scraper misses it | High | Fabric Eng | Add alias to telemetry scraper; vendor to document the rename |
| 3 | Mitigation: shut port, replace optic | Mitigation matches | — | — | — |

Decisions (recorded):
- Keep firmware 28.39.1002 (counter rename is the only delta).
- Lower UFM symbol-error threshold next change window.
- Telemetry scraper fix is a one-week task.

Follow-ups:
- [ ] (Fabric Eng, by <YYYY-MM-DD>) Lower UFM threshold.
- [ ] (Fabric Eng, by <YYYY-MM-DD>) Add `rx_pcs_symbol_err` alias.
- [ ] (Vendor, by <YYYY-MM-DD>) Publish counter-rename in release
  notes.

### 2.4 Cadence

- Roadmap: reviewed monthly, updated on every vendor announcement.
- Drill: one per quarter at minimum, one per high-severity vendor
  release at minimum. Any drill in the quarter counts for both.
- Drill facilitator rotates; scribe is a different person from the
  facilitator (so the facilitator can focus).

A programme that drills less than once per quarter has no muscle
memory when a real incident lands.

## 3. Validation steps

A learner submission is valid if a reviewer can confirm all of:

1. The roadmap is a table with one row per tracked vendor component,
   each row naming current version, next release, programme action,
   and an owner.
2. No roadmap row invents a version number or date; all unknowns are
   `<!-- source-pending: ... -->`.
3. The drill script template contains all seven numbered sections
   (metadata, pre-read, failure mode, detection, walk, deltas,
   decisions, follow-ups).
4. At least one worked drill is attached, with observed deltas
   captured (even "no deltas" counts, if explicit).
5. Every drill follow-up has an owner and a date.
6. The roadmap and drill cadences are stated and non-trivial (not
   "ad hoc").
7. At least one row of the drill's *deltas* references a counter,
   log, or dashboard the fabric team can actually read today
   (grounded in mod-109 or equivalent). A delta that is only words
   is not a delta.

## 4. Rubric / review checklist

| #   | Criterion | Weight |
| --- | --- | --- |
| R1  | Roadmap table includes all programme-tracked components (NIC FW, switch OS, SM, NCCL, server BIOS, storage NIC). | 10% |
| R2  | Every roadmap row has current-pin, next-release, programme-action, and owner. | 15% |
| R3  | Factual gaps are marked `<!-- source-pending: ... -->`; no invented versions or dates. | 15% |
| R4  | Drill script template present with all 7 sections. | 10% |
| R5  | Worked drill attached with a specific named failure mode and a pre-read. | 10% |
| R6  | Observed-delta table filled, each row naming severity, owner, and follow-up. | 15% |
| R7  | Decisions recorded *in the drill note*, not deferred to a ticket. | 5% |
| R8  | Follow-ups have owners and dates; none are "TBD". | 10% |
| R9  | Cadence (roadmap monthly, drill ≥ 1/quarter) is specified. | 5% |
| R10 | Submission names at least one AI RMF function / category (MANAGE or MAP) the drill answers to. | 5% |

Pass bar: ≥ 70% total *and* R3 (no invented facts) and R6 (observed
deltas) both scored. Those two are what distinguishes a real drill
from a status update.

## 5. Common mistakes

- **Writing a feed, not a roadmap.** Listing every vendor release
  without a programme action is a reading list. A roadmap commits the
  team to a response.
- **"Always latest" rows.** The row must name the version on the
  floor today, with the date it was pinned. "Latest" is the pre-state
  of every outage.
- **Inventing dates or version numbers.** The source policy for the
  work packet explicitly blocks this; roadmap gaps must be
  `<!-- source-pending: ... -->`.
- **Failure-mode drill becomes a vendor sales call.** Without a
  pre-read, the vendor leads with roadmap slides. The pre-read is
  what makes the hour engineering.
- **Covering three failure modes in one drill.** Drills are narrow by
  design. Three shallow walks are worse than one deep one; schedule
  three drills.
- **Follow-ups without owners.** A follow-up list with no owners is a
  wish list; the next drill will re-surface the same gaps.
- **Not scribing.** If no-one writes the deltas down in real time,
  the drill is a conversation, not an artefact. Rotate facilitator
  and scribe so the facilitator can focus.
- **Treating the drill as hypothetical.** The failure mode must be
  one the fleet has seen or one the vendor has publicly documented;
  "what if a cosmic ray flips the VRF table" is not a drill, it is a
  thought experiment.
- **Skipping drills during stable quarters.** Stable quarters are
  when the muscle memory decays. The drill is cheap; a sev-1 against
  cold muscle memory is not.
- **Running the drill without the vendor present.** Without the
  vendor, there is no "expected" column; the drill degenerates into a
  self-postmortem.

## 6. References

- NIST AI Risk Management Framework (AI RMF 1.0) — **MANAGE** and
  **MAP** functions, especially MANAGE-1 and MAP-4:
  <https://www.nist.gov/itl/ai-risk-management-framework>
- NIST AI RMF Playbook (worked examples for MANAGE and MAP
  categories) — <https://airc.nist.gov/AI_RMF_Knowledge_Base/Playbook>
- NIST SP 800-161r1, *Cybersecurity Supply Chain Risk Management
  Practices* (for the third-party / vendor side of §2.6 roadmap
  risk) — <https://csrc.nist.gov/pubs/sp/800/161/r1/final>
- MITRE ATLAS (used to label supply-chain-style risks in the roadmap
  that cross into AI-system threat models) —
  <https://atlas.mitre.org/>
- Google SRE book, chapter "Postmortem Culture" (as a model for the
  decisions-in-the-note discipline the drill borrows) —
  <https://sre.google/sre-book/postmortem-culture/>

<!-- Source-policy note: vendor-specific release dates and version
numbers are the type of claim this work packet forbids inventing.
Every such cell is `<!-- source-pending: ... -->` until a reviewer
confirms it against the vendor's published notes. NIST AI RMF and SP
800-161r1 are the authoritative governance anchors; MITRE ATLAS is
used to label vendor-side risks that touch AI-system threat models,
not as a replacement for the vendor's own documentation. -->
