# exercise-04: Reference Architecture Translation Drill — Solution

## 1. Solution overview

Vendor and hyperscaler *reference architectures* (RAs) — e.g.,
NVIDIA SuperPOD / Base Command Manager, Meta Grand Teton /
OCP-published designs, Microsoft Azure HPC/AI reference designs,
NVIDIA Spectrum-X and Quantum-2 reference pods — are the industry's
public description of a working AI fabric at a given scale. They are
not drop-in deployments. Every RA assumes a site that the local
programme does not have: a specific rack power envelope, a specific
cooling topology, a specific cable vendor, a specific scheduler
stack, a specific tenant model.

The translation drill is the artefact that converts an RA into a
site-specific deployment plan without silently inheriting
assumptions that do not hold locally. The learner's deliverable is:

1. A *mapping table* from RA primitives to local primitives.
2. A *delta list* of RA assumptions that fail locally, each with a
   named mitigation.
3. A *decision log* of every deviation from the RA, with the reason
   recorded.

This is a design exercise. The solution below provides a worked
translation of a representative two-tier rail-optimised AI-training
RA (consistent with the physical topology used in mod-106 /
mod-111 exercises) into a site whose constraints match those used in
the rest of this curriculum. The specific published RA document from
each vendor is referenced generically; concrete version numbers must
be filled in from the vendor's current publication and marked
`<!-- source-pending: ... -->` where not yet confirmed.

## 2. Worked translation — implementation

### 2.1 Reference architecture under translation

The reference used in this solution is *"two-tier rail-optimised AI
training pod"*, i.e., the shape standard across major vendor RAs:

- N GPU nodes, G GPUs/node, R rails (typically R = G, one NIC per
  GPU).
- One leaf switch per (set of nodes) per rail; spine switches
  aggregating leaves within and across rails.
- A dedicated storage fabric or shared data path to the
  AI-training storage array.
- A separate management / out-of-band network.
- A scheduler stack (Slurm or Kubernetes with gang scheduling) that
  understands the fabric topology (mod-111 topology.conf / Volcano).
- A fabric manager (UFM for IB, or NVUE/SONiC-based automation for
  Ethernet) and standard telemetry (mod-109).

The RA will typically prescribe specific NIC, switch, cable, and
optic SKUs. The translation drill does not keep the SKUs; it keeps
the *roles*.

### 2.2 Translation table — RA primitives to local primitives

| # | RA primitive | RA says | Local programme has / will have | Translation action |
| - | --- | --- | --- | --- |
| 1 | GPU node | 8 GPUs / node, 8 NICs / node (one per rail) | Same (Pod-A1 reference from ex-01) | Direct map; keep rail count = NIC count. |
| 2 | Leaf switch | Specific vendor SKU with port count X at speed Y | Local SKU (<!-- source-pending: site SKU -->) at speed Y′ | Keep the role (first-hop switch for a block of nodes); confirm radix × speed meets the oversubscription ratio stated by the RA. If local switch has lower radix, add a second leaf per block and record the deviation in §2.5. |
| 3 | Spine switch | Specific vendor SKU; number sized for 1:1 non-blocking | Local SKU and radix | Keep *non-blocking spine* as the invariant; size spine count from local radix. Non-blocking is the invariant to protect; vendor choice is not. |
| 4 | Fabric topology | Rail-optimised fat tree, planar wiring | Same intent | Keep the rail-optimised wiring. This is the *reason* RAs exist; swapping to a generic fat tree silently halves advertised busbw. |
| 5 | Storage fabric | Dedicated fabric at a specified speed, N links per storage node | Local storage + fabric | Keep "dedicated fabric", confirm per-storage-node link budget separately with the storage team (mod-108). |
| 6 | Management network | Separate OOB VLAN, documented IP plan | Local OOB plan | Direct map; the RA's exact VLAN numbers are not kept. |
| 7 | Fabric manager | Named FM product (UFM, NVUE controller, Apstra, etc.) | Local choice (per ex-03) | Keep the *function* (subnet management / policy rendering / drift detection), not the product. |
| 8 | Scheduler integration | RA's scheduler of choice (e.g., Slurm with topology/tree, or K8s with Volcano) | Local scheduler (mod-111) | Keep topology awareness; the RA's specific `topology.conf` tree must be regenerated locally, not copy-pasted (every node ID differs). |
| 9 | Telemetry | gNMI / SNMP / vendor streaming; specific collector | Local collector (mod-109) | Keep the counter list; translate the collector binding. |
| 10 | Burn-in protocol | RA cites specific perftest / nccl-tests harness | Local burn-in (mod-112) | Keep the *acceptance thresholds* that the RA advertises; replace the harness only if local is strictly a superset. |

**Rule of thumb for every row:** *keep the role, do not keep the
SKU; keep the invariant, do not keep the value*. The RA is a shape
to inherit, not a parts list to copy.

### 2.3 Assumption-delta list

Every RA has silent assumptions. The delta list is the point of the
drill. Each delta names the assumption, the local reality, and the
mitigation.

| # | RA assumption | Local reality | Impact if left silent | Mitigation |
| - | --- | --- | --- | --- |
| A1 | Rack power envelope ≥ X kW per rack | Local racks: <!-- source-pending: site kW --> kW | Nodes do not fit per rack; rail wiring crosses rack rows and inflates cable count | Re-plan node-per-rack density; may require re-cabling leaves across rows |
| A2 | Specific optic SKU at specific reach | Local reach differs | Optic choice flips between SR / FR / LR; cost and burn-in failure rate shift | Choose the local optic SKU; retest burn-in optic-failure threshold |
| A3 | Single-vendor NOS | Programme chose multi-vendor open NOS (ex-03 recommendation) | RA's automation playbooks assume single NOS schema | Re-author automation per NOS (see ex-05) |
| A4 | Scheduler is single-tenant | Programme targets multi-tenant Y2 (ex-01) | RA's QoS plan may not cover tenant isolation | Add pKey/VRF tenant plan (mod-110 ex-02) |
| A5 | Fabric manager has dedicated out-of-band management | Local OOB bandwidth shared with BMC traffic | FM control traffic contends with BMC under incident conditions | Size OOB separately; or isolate FM to dedicated VLAN |
| A6 | RA quotes busbw numbers tested on specific NCCL version | Local NCCL pinned to a different version | Learner expects advertised number but hits ±5–15% variance | Re-run acceptance on local NCCL pin (mod-112 ex-02) |
| A7 | RA assumes homogeneous GPU generation | Local pod mixes generations across phases | Collective bandwidth paces to slowest GPU; power envelope mismatch | Partition pod by generation; keep topology awareness at partition boundary |
| A8 | RA diagrams a single DC footprint | Local programme has inter-DC extension on roadmap | DCI encryption / congestion story not in RA | Carry mod-110 ex-01 MACsec plan separately |

The *impact if left silent* column is the point. An RA deviation
that is recorded as a deviation is engineering. An RA deviation that
is quietly implemented is a near-term incident.

### 2.4 Decision log (deviations)

Every row where the local plan departs from the RA must be captured
in a decision log so future reviewers can tell deliberate choices
from accidents.

Example entries:

> **DL-01.** RA calls for a single-NOS integrated-stack fabric; local
> programme adopted multi-vendor open NOS (SONiC on Broadcom) per
> ex-03 recommendation. Rationale: lower lock-in exposure and better
> fit to in-house skill mix. Trade-off accepted: more
> integration-engineering effort at day 1, mitigated by mod-111 and
> ex-05 automation.

> **DL-02.** RA calls for rail-optimised wiring with N racks of 4
> nodes each; local power envelope only supports 3 nodes/rack.
> Deviation: 3 nodes/rack with leaves crossing one additional row.
> Rationale: power. Trade-off: additional cross-row fibre length
> (checked against optic SR/LR budget in A2).

> **DL-03.** RA cites specific burn-in sweep duration of X hours;
> local programme extends to Y hours per mod-112 ex-01. Rationale:
> local optic failure-rate data from ex-02 drill. No trade-off
> against RA guarantees.

Rules for decision-log entries:

1. Named deviation (what the RA said, what we did).
2. Rationale, in one sentence.
3. Trade-off accepted, named (not "none" without justification).
4. Dated and signed by the Accountable owner for the affected RACI
   row (ex-01 §2.3).

### 2.5 Translation quality gate (what "done" looks like)

A translation is considered complete when:

- Every RA primitive appears in the mapping table in §2.2 with a
  translation action — "direct map" is a valid action if it is
  defensible.
- The assumption-delta list in §2.3 has at least one row for
  power, cooling, rack density, and optics (these four almost
  always differ by site).
- Every departure from the RA is a numbered decision-log entry.
- The resulting site plan does not quote any vendor-advertised
  performance number verbatim; local acceptance numbers come from
  mod-112, not from the RA.
- Factual claims about vendor SKUs, power envelopes, or performance
  numbers that cannot yet be sourced are marked
  `<!-- source-pending: ... -->`.

## 3. Validation steps

A learner submission is valid if a reviewer can confirm all of:

1. The submission names the specific RA (document, version, vendor)
   being translated. "A generic SuperPOD" is not sufficient; the
   version is part of the artefact.
2. The mapping table (§2.2) exists and has at least ten rows,
   covering compute, leaf, spine, topology shape, storage,
   management, fabric manager, scheduler, telemetry, and burn-in.
3. The assumption-delta list (§2.3) has at least one row for each
   of rack power, cooling, rack density, optics.
4. Every delta row names an *impact-if-silent* and a *mitigation*.
5. A decision log (§2.4) lists every deviation from the RA with
   rationale and trade-off; "direct map" rows do not need an entry
   in the decision log.
6. The local burn-in / acceptance plan is referenced (mod-112) and
   explicitly supersedes the RA's advertised numbers.
7. Any invented vendor SKU, performance number, or power envelope
   results in a failed validation; those must be
   `<!-- source-pending: ... -->`.

## 4. Rubric / review checklist

| #   | Criterion | Weight |
| --- | --- | --- |
| R1  | RA under translation is named by document, vendor, and version. | 5% |
| R2  | Mapping table covers all RA primitive roles (compute, leaf, spine, topology, storage, management, FM, scheduler, telemetry, burn-in) — at least 10 rows. | 20% |
| R3  | Translation actions preserve *role* and *invariant*, not SKU and value. | 10% |
| R4  | Assumption-delta list has rows for power, cooling, rack density, optics at minimum. | 15% |
| R5  | Each delta row has impact-if-silent and mitigation. | 10% |
| R6  | Decision log present; every deviation has rationale and trade-off. | 15% |
| R7  | Local acceptance / burn-in referenced (mod-112) and takes precedence over advertised RA numbers. | 10% |
| R8  | No invented SKU / performance number; unknowns are `<!-- source-pending: ... -->`. | 10% |
| R9  | Submission identifies which decisions ladder up to NIST AI RMF categories (e.g., MAP-4 third-party components). | 5% |

Pass bar: ≥ 70% total *and* R4 (deltas) and R6 (decision log) both
scored. Those two guarantee the translation is traceable.

## 5. Common mistakes

- **Copy-pasting SKUs.** The RA's specific switch or NIC model is
  not the invariant; the *role* and the *speed/radix/oversubscription
  invariants* are. A matrix of SKUs only is a parts list, not a
  translation.
- **No assumption-delta list.** Every RA has hidden assumptions;
  silently inheriting them is a near-term incident waiting to happen.
- **Missing the power/cooling row.** Rack power envelope and cooling
  footprint are the two assumptions most RAs under-document, and the
  two most likely to differ by site.
- **Quoting vendor-advertised numbers as local SLOs.** The RA's
  busbw number belongs in the "expected" column of acceptance
  (mod-112), not in the charter's SLOs. Replace with locally-measured
  numbers.
- **No decision log for deviations.** Six months later, a reviewer
  cannot tell which deviations were deliberate and which were
  shortcuts.
- **Treating the RA as a plan.** The RA is a reference; the local
  plan is the translation. Learners sometimes submit the RA
  unchanged — this is a failing submission.
- **Translating only the compute fabric.** Storage, management, and
  OOB are part of the RA; skipping them leaves gaps that surface on
  day 1.
- **No version on the RA citation.** RAs ship new revisions; an
  untagged citation translates whatever was current when the author
  looked, which is not auditable.
- **Inventing SKU specs.** The source policy blocks this; use
  `<!-- source-pending: ... -->` and move on.
- **No link to downstream modules.** The translation picks up from
  mod-106 (topology), mod-108 (storage), mod-109 (telemetry),
  mod-110 (isolation), mod-111 (scheduler), mod-112 (acceptance).
  A translation that reinvents these is wasting work.

## 6. References

### Reference-architecture publications (translation sources)

- NVIDIA DGX SuperPOD / Base Command Manager reference architectures
  (version-specific; translation drill must record which revision was
  used) — <https://docs.nvidia.com/dgx-superpod/>
- NVIDIA Spectrum-X / Quantum-2 AI networking reference pods —
  <https://docs.nvidia.com/networking/>
- Open Compute Project (OCP) *AI/HPC* and *Grand Teton* designs —
  <https://www.opencompute.org/>
- Microsoft Azure HPC/AI reference architectures —
  <https://learn.microsoft.com/azure/architecture/>
- IBTA, *InfiniBand Architecture Specification* (keeps the
  role/invariant definitions consistent across translations) —
  <https://www.infinibandta.org/>

### Governance anchors

- NIST AI Risk Management Framework (AI RMF 1.0), **MAP** (MAP-4 —
  third-party components and software; MAP-5 — system environment)
  and **MANAGE** categories — <https://www.nist.gov/itl/ai-risk-management-framework>
- NIST SP 800-161r1, *Cybersecurity Supply Chain Risk Management
  Practices* — <https://csrc.nist.gov/pubs/sp/800/161/r1/final>
- MITRE ATLAS (adjacent framework; translation drills can surface
  supply-chain-style AI-system threats) —
  <https://atlas.mitre.org/>

### Related internal modules (role sources)

- `mod-106` — Topology and rail engineering
- `mod-108` — Storage fabric for AI
- `mod-109` — Fabric observability and telemetry
- `mod-110` — Fabric security and multi-tenant isolation
- `mod-111` — Scheduler and platform integration
- `mod-112` — Qualification, benchmarks, and incident response

<!-- Source-policy note: specific RA document versions, current
vendor SKU specs, site power envelopes, and per-site optic reach
budgets are the type of facts the work packet forbids inventing.
Every such cell is `<!-- source-pending: ... -->` until confirmed
against the vendor's published RA or the site's own records. The
translation table uses *roles* and *invariants* rather than vendor
specifics, so the artefact remains correct across RA revisions. -->
