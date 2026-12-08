# exercise-01: AI Fabric Program Charter for One Team — Solution

## 1. Solution overview

An AI-fabric program sits across at least five functional lines —
compute / GPU, network and fabric, storage, platform / SRE, security,
and (further out) procurement, finance, and the research / data-science
customer. A program *charter* is the one page every one of those
groups agrees to before any switch is ordered or any `topology.conf`
is written. Without it the fabric engineer answers the same questions
over and over, the scope creeps every quarter, and quarterly spend is
spent chasing requests that were never promised.

This exercise is scoped deliberately narrow: author a charter for
*one team* (a single AI-fabric engineering team, not the enterprise
AI programme). The deliverable is a short, specific document — not a
treatise — that a learner's manager could sign without rewriting it.
It is a design exercise; the artefact is written prose and a RACI
table, not running code.

The solution produces:

1. A worked reference charter for a plausible AI-fabric engineering
   team (deliberately populated with the kind of specifics a real
   charter would carry — rail count, target QoS SLOs, named
   stakeholder roles).
2. A section-by-section rationale that explains *why* each field is
   present and how to tell a well-written one from a hand-wavy one.
3. A validation and rubric a reviewer can apply to any learner
   submission.

The reference charter is framed against the NIST AI Risk Management
Framework (AI RMF 1.0) Core functions — **Govern, Map, Measure,
Manage** — so that fabric-level commitments ladder up to the
organisation's AI risk posture rather than sitting as a loose
engineering wish-list.

## 2. Worked charter — implementation

Below is the reference charter for a single team: *"Fabric
Engineering, Pod-A1"*. It is deliberately specific; edit the proper
nouns and numbers before re-using it on a different team.

---

### 2.1 Mission (one sentence)

> Build, operate, and continuously qualify the InfiniBand + Ethernet
> AI fabric for Pod-A1 so that researcher training jobs achieve the
> advertised collective bandwidth within the published tail-latency
> budget, with no single tenant able to degrade another.

A good mission sentence identifies the *fabric*, the *consumer*, the
*quality bar*, and the *isolation contract* in one breath. If any of
those four is missing, the charter cannot be used to adjudicate
trade-offs later.

### 2.2 Scope

**In scope.**
- All intra-DC compute-fabric switches, NICs, cables, optics, and the
  subnet-manager / fabric controller for Pod-A1.
- The storage-fabric link from Pod-A1 compute tier to the AI storage
  array (as measured at the storage-side ingress port).
- Topology authoring (`topology.conf`, NVUE / SONiC configs), fabric
  policy (QoS, pKey/VRF), and fabric telemetry.
- Fabric qualification protocols: burn-in, acceptance tests,
  regression sweeps after any firmware change.

**Out of scope (explicitly named).**
- GPU hardware procurement and firmware life-cycle — owned by the
  compute team.
- Host-OS / driver stack beyond the NIC driver and OFED userspace —
  owned by the platform team.
- Scheduler and workload policy (Slurm / Kueue) — owned by platform;
  the fabric team provides the `topology.conf` *inputs*.
- Application-level tuning of NCCL / UCX beyond published defaults —
  owned by the research-infra team; the fabric team publishes
  recommended envs, it does not tune per-model.
- Inter-DC links (DCI MACsec rollout is a separate programme).

An out-of-scope list is the single most important part of a charter.
Every item in it is a documented refusal, not a gap — the owning team
is named so a stakeholder knows where to go instead.

### 2.3 Stakeholders and RACI

| Activity | Fabric Eng (A1) | Compute / GPU | Platform / SRE | Storage | Security | Research (customer) | Procurement |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Topology authoring (`topology.conf`, NVUE) | R, A | C | C | I | I | I | — |
| QoS / pKey / VRF policy | R, A | I | C | C | C | I | — |
| Burn-in + acceptance protocol | R, A | C | C | C | I | I | I |
| NCCL / UCX recommended defaults | R, A | C | C | I | I | C | — |
| Fabric incident response (sev-1/2) | R, A | C | R | C | I | I | — |
| Fabric vendor engagement and roadmap | R, A | C | I | C | I | I | C |
| Fabric budget + replacement cycle | C | I | I | I | I | I | R, A |
| Multi-tenant isolation audit | R | I | I | C | A | I | — |

Legend: **R**esponsible, **A**ccountable, **C**onsulted, **I**nformed.
There must be exactly one *A* per row. A learner submission with more
than one A on any row has not actually made a decision; a submission
with zero Rs has written an advisory group, not a team.

### 2.4 Deliverables and milestones

Twelve-month rolling horizon. Every deliverable has an *owner* and a
*measurable exit criterion*; dates are illustrative.

| # | Deliverable | Exit criterion (measurable) | Target quarter |
| - | --- | --- | --- |
| D1 | Burn-in protocol v1 (documented in mod-112) | Full protocol executed against Pod-A1; `OutErrs=0` across 72h; report signed by compute + fabric. | Q1 |
| D2 | Baseline acceptance BW report | `nccl-tests all_reduce_perf` matches vendor-advertised busbw ±5 % at 8/16/32-node scale. | Q1 |
| D3 | Published `topology.conf` + policy git repo | Change is gated by two-reviewer PR and CI dry-run; no console edits. | Q2 |
| D4 | Tenant isolation acceptance | pKey/VRF crosstalk test (mod-110) shows 0 packets between tenants A and B under worst-case traffic. | Q2 |
| D5 | Fabric telemetry SLO board live | ECN, PFC, port-error counters streamed with ≤ 60 s staleness; SLO board linked from oncall runbook. | Q3 |
| D6 | Quarterly vendor drill | One scripted failure-mode drill per quarter (see ex-02) with vendor on the call. | Q3 onwards |
| D7 | Post-incident learning review | Every sev-1/2 fabric incident reaches a signed-off review ≤ 10 business days. | Ongoing |

Every row names a *document or dashboard* that a reviewer can open,
not a verb. "Improve telemetry" is not a deliverable; "SLO board with
≤ 60 s staleness, URL in runbook" is.

### 2.5 Success metrics (SLOs the team signs up to)

- **Qualified capacity.** ≥ 95 % of Pod-A1 fabric ports in a
  qualified state (last acceptance sweep passed within 30 days).
- **Collective bandwidth.** 32-node all-reduce busbw ≥ 90 % of
  vendor-advertised line rate on the standard benchmark harness.
- **Isolation.** Zero confirmed cross-tenant leakage events per
  quarter (confirmed = verified via telemetry, not reported).
- **Change safety.** ≥ 95 % of fabric changes land via CI-gated PR;
  ad-hoc console edits only during a declared incident.
- **Vendor responsiveness.** Mean time-to-vendor-engagement on sev-1
  ≤ 30 min, measured from paging the on-call vendor contact.

Each SLO must be *measurable with existing telemetry* at the time the
charter is signed. A charter that commits to a metric the team cannot
yet see is a charter that will miss its first quarterly review.

### 2.6 Risks and assumptions

- **Assumption:** Pod-A1 fabric stays on a single vendor's reference
  design for the charter year. A mid-year switch vendor migration
  invalidates every SLO and triggers a re-charter.
- **Assumption:** Compute team honours the qualified NIC firmware
  pins; drift is detected within 24 h.
- **Risk:** Spine-tier optics have shown a 1.1 % failure rate in burn-in
  (mod-112). Replacement cycle is on procurement's critical path.
- **Risk:** Security team's MACsec on DCI (mod-110 ex-01) depends on
  key rotation this team does not own; a key-rotation incident will
  surface as a fabric outage.

A charter without a named risk register is aspirational. A charter
without a named *assumption* register is worse: when the assumption
breaks (vendor change, firmware drift) nobody goes back to re-open
the charter, and the team keeps signing up to the old SLOs under new
physics.

### 2.7 Governance (how changes to this charter happen)

- Charter is a living document in git; any change is a PR.
- Minor edits (clarifications, typos) merge on one reviewer.
- Any change to scope, RACI, SLOs, or budget requires sign-off from
  the Accountable owner for every affected row — "A" column in §2.3.
- The charter is reviewed in full at each quarterly business review.
- Per NIST AI RMF 1.0 **Govern** category (GOVERN-1.1 — "Legal and
  regulatory requirements involving AI are understood, managed, and
  documented") charter must call out which organisational AI-risk
  obligations the fabric is in the critical path for.

This section is what distinguishes a charter from a wiki page. If
there is no explicit rule for how the charter itself changes, it
becomes stale within one quarter.

---

## 3. Validation steps

A learner submission is valid if a reviewer can confirm all of:

1. The mission sentence (§2.1) names the fabric, the consumer, the
   quality bar, and the isolation contract. Count the four.
2. The scope section (§2.2) has both an *in-scope* and an
   *out-of-scope* list, and every out-of-scope item names the owning
   team. An out-of-scope list with un-owned items is a gap list, not a
   refusal list.
3. The RACI table has exactly one *A* per row and at least one *R*
   per row. A `grep`-style audit is enough: count A's and R's per row.
4. Every deliverable in §2.4 has a measurable exit criterion — a file,
   dashboard, or counter a reviewer could open — not a verb.
5. Every SLO in §2.5 names *how it is measured today* (named counter,
   tool, or dashboard). SLOs without a measurement source are
   aspirations.
6. The risks section (§2.6) separates *risks* (uncertain outcomes)
   from *assumptions* (things taken as given). Both lists are
   non-empty.
7. The governance section (§2.7) specifies how the charter itself is
   edited — i.e., it is explicit about the meta-rule.
8. The charter references at least one external framework (AI RMF
   function, ZTMM pillar, module number) so the fabric commitments
   ladder up to a higher-level obligation.

## 4. Rubric / review checklist

| #   | Criterion | Weight |
| --- | --- | --- |
| R1  | Mission sentence contains all four elements (fabric, consumer, quality bar, isolation). | 10% |
| R2  | Scope includes both *in* and *out*; out-of-scope items each name an owning team. | 15% |
| R3  | RACI table has exactly one A per row and at least one R per row. | 15% |
| R4  | Deliverables are each attached to a *measurable* exit criterion (document, dashboard, counter). | 15% |
| R5  | SLOs each name the counter/tool used to measure them today. | 15% |
| R6  | Risks and assumptions are listed separately; both lists non-empty. | 10% |
| R7  | Governance section specifies how the charter itself is amended. | 10% |
| R8  | Charter cites at least one external framework (NIST AI RMF function, ZTMM pillar, or a module number) and does not misquote it. | 5% |
| R9  | No invented metrics; numeric SLOs are achievable with current telemetry or marked as a "target once telemetry lands" with an owner. | 5% |

Pass bar: ≥ 70% total *and* R3 (RACI) and R5 (SLO measurability) both
scored. Those two guarantee the charter is actionable; everything
else is prose quality.

## 5. Common mistakes

- **Writing a vision statement instead of a charter.** "Deliver
  world-class AI networking" commits the team to nothing. A mission
  sentence must be falsifiable; "achieve ≥ 90 % advertised busbw" is
  falsifiable.
- **Omitting the out-of-scope list.** Every scope boundary that is
  not written down is a boundary the team re-litigates every quarter.
- **Multiple As in a RACI row.** Shared accountability is no
  accountability; pick one. Consulted roles are where the "we all
  care" sentiment belongs.
- **SLOs that reference metrics the team cannot see.** Signing up to a
  tail-latency SLO without a telemetry source that measures tail
  latency is a near-term self-inflicted miss. Either land the
  telemetry first or state the SLO as *aspirational, target by Qn*
  with the owner.
- **Charter as a wiki page.** If the file is not in version control
  with a review rule, it drifts. Put it next to `topology.conf` in the
  same repo so the same gate applies.
- **Confusing risks with assumptions.** "Vendor supports us" is an
  assumption (something taken as given); "firmware regression in
  v23.07" is a risk. A charter that merges the two cannot be reviewed
  for either.
- **Setting a 12-month horizon with no quarterly checkpoints.** A
  charter with only end-of-year deliverables is a charter that will
  get re-written six months in.
- **Citing frameworks the charter does not actually use.** Naming
  "NIST AI RMF" in the governance section without saying *which
  function or category* the fabric answers to is cargo-culting the
  reference. If the charter mentions GOVERN or MAP, point to the
  specific category number (GOVERN-1.1, MAP-3.1, etc.).
- **No governance clause.** Every charter needs a rule for its own
  amendment; otherwise the "signed" version decays silently.

## 6. References

- NIST AI Risk Management Framework (AI RMF 1.0), January 2023 —
  <https://www.nist.gov/itl/ai-risk-management-framework>
- NIST AI RMF 1.0 *Core* (Govern / Map / Measure / Manage functions
  and categories) — <https://airc.nist.gov/AI_RMF_Knowledge_Base/AI_RMF>
- NIST AI RMF Playbook (worked examples of category-level actions) —
  <https://airc.nist.gov/AI_RMF_Knowledge_Base/Playbook>
- PMI, *A Guide to the Project Management Body of Knowledge* (PMBOK)
  §4 — Project Charter (definition of the artefact and its sections)
  — <https://www.pmi.org/>
- MITRE ATLAS (used to flag which fabric commitments relate to
  AI-system risks in §2.6) — <https://atlas.mitre.org/>
- OWASP Machine Learning Security Top 10 (adjacent framework for
  naming which research-side risks the fabric is in the path of) —
  <https://owasp.org/www-project-machine-learning-security-top-10/>

<!-- Source-policy note: NIST AI RMF 1.0 is the primary governance
anchor because this is an AI-fabric program; MITRE ATLAS and OWASP
ML Top 10 are referenced only to label risks that fall partly on the
fabric and partly on the consuming AI system. PMBOK is cited only as
the generic source for the *charter* artefact; its definitions are
public, so the §2 structure above (mission / scope / stakeholders /
deliverables / metrics / risks / governance) is not invented. -->
