# Exercise 03 — Role Scope and Deferral Contract — Reference Solution

## 1. Solution overview

The deliverable is a written **role scope + deferral contract** for an AI Network Engineer. It has three columns: *what the role owns end-to-end*, *what the role contributes to (but does not own)*, and *what the role explicitly defers to another function*. The purpose is to close the two failure modes that bracket this role:

- **Under-scoping:** the engineer touches only the switches, and the cluster breaks at the NIC, in the collective library, or in the scheduler plug-in with no owner.
- **Over-scoping:** the engineer is expected to tune GPU kernels, debug Python, or own storage filesystems. Time disappears into adjacent roles, and the fabric regresses.

A correct answer is explicit, defensible, and testable: each line can be converted into an on-call runbook entry that says "if alert X fires, page this role; if alert Y fires, page the other role."

This contract feeds [[exercise-01-ai-cluster-fabric-stack-diagram]] (owners per layer) and is consumed by downstream incident-response modules.

## 2. Worked answer

### 2.1 Role summary (one paragraph)

The AI Network Engineer owns the design, deployment, qualification, tuning, observability, and incident response of the **inter-node RDMA fabric** (InfiniBand or RoCEv2/Ethernet) and the **storage fabric** that connects GPU compute nodes to parallel/object storage. They own the NIC side of each host (driver/firmware versioning, queue configuration, GPUDirect-RDMA enablement). They are a contributing stakeholder — not the owner — on the intra-node GPU fabric (NVLink/NVSwitch), on the collective library stack (NCCL/RCCL/libfabric tuning), and on the scheduler/platform integration. They explicitly defer front-end/management networking, identity, corporate networking, filesystem semantics, GPU host OS, and model-level workload tuning to other functions.

### 2.2 Three-column role map

| Owns (end-to-end) | Contributes to (not the owner) | Defers to |
|---|---|---|
| Back-end RDMA fabric: physical plant, topology, cabling plan, optics, break-fix SLA | Collective-library tuning (NCCL/RCCL/MSCCL/SHARP); supplies fabric-aware knobs | Front-end / management network (SRE / Platform / Corp-IT) |
| Fabric transport posture: IB SM/UFM or RoCEv2 PFC/ECN; QoS (SL/VL or DSCP) | Scheduler / orchestrator integration (Slurm topology plugins, k8s CNI, MPI launchers) | Identity, SSO, corp DNS (Corp-IT / Security) |
| NIC side on each host: firmware, driver, OFED/DOCA-equivalent stack version, queues, GPUDirect-RDMA enablement | Intra-node GPU fabric (NVLink/NVSwitch): participates in link-health triage; owns NIC↔GPU path | GPU driver + GPU host OS (Platform / Compute team) |
| Storage fabric: RDMA path to parallel FS / object store; GPUDirect Storage NIC-side enablement | Storage filesystem engineering (Lustre/GPFS/WEKA/DAOS internals) | Filesystem semantics, data-protection policy (Storage team) |
| Fabric observability: counters, telemetry pipeline, SLI definitions, dashboards | Overall cluster SLOs; contributes fabric SLI panels | Model-level performance tuning (ML / Research engineering) |
| Multi-tenant isolation at the fabric layer: P_Keys / VRF / VLAN / EVPN segmentation | Cluster-level security posture; contributes fabric controls | Application-level AuthN/Z, secrets, image signing (Security / Platform) |
| Fabric qualification: burn-in, link-level, bandwidth, loss, congestion-control validation | Full-system qualification: contributes fabric chapter of the run book | Workload-level qualification (ML / MLPerf-style runs) |
| Fabric incident response: break-fix, cable swap, config rollback, vendor escalation | Cross-cutting cluster incidents: contributes fabric forensic timeline | Node-level hardware RMA (DC Ops / Platform) |
| Vendor and roadmap engagement for fabric gear (NICs, switches, cables, optics, fabric mgmt SW) | Capacity planning across compute + storage + fabric | Procurement, contracts, legal (Procurement / Legal) |

### 2.3 Deferral contract — explicit, testable

A good deferral contract reads like a routing table. One signal in → one owner out. Below is a reference version; the learner tailors it to their org.

| Trigger / signal | Primary owner | AI Network Engineer role |
|---|---|---|
| Fabric link down / port flap / optical error | AI Network Engineer | Own |
| PFC pause-rate spike / ECN mark-rate spike on back-end | AI Network Engineer | Own |
| NCCL timeout / all-reduce hang across nodes | AI Network Engineer (first responder for fabric isolation) | Own fabric triage; hand off to collective-library / workload team if fabric is clean |
| NCCL low throughput at scale (tuning) | Collective / Workload team | Contributor — provides fabric topology hints, flow-control counters |
| GPU Xid / NVLink link-state fault inside a node | Platform / GPU team | Contributor — rules out NIC and back-end involvement |
| Parallel FS read latency regression | Storage team | Contributor — confirms storage fabric clean (RDMA counters, PFC, ECN) |
| k8s scheduler not placing GPU pods | Platform team | Contributor — confirms CNI / RDMA device plugin healthy |
| SSH to node broken; management plane alerts | SRE / Corp-IT | Defer |
| Identity / SSO / corp DNS failure | Corp-IT / Security | Defer |
| Model loss diverging / training-step time high with clean fabric | ML / Research team | Defer (after confirming fabric clean) |
| Supply-chain / CVE on switch or NIC firmware | Shared: AI Network Engineer + Security | Co-own fabric remediation |

### 2.4 The deferral conversation (template)

When another team pushes work outside the contract, the engineer responds with:

1. **State of the fabric.** "Fabric SLIs are green/red: <list>. Here are the counters."
2. **Hand-off.** "This signal points at <subsystem>; owner is <team>. Fabric team is standing by to re-engage if their triage surfaces a fabric indicator."
3. **Contribution offer.** The engineer names the artifacts they can contribute (topology map, link counter dump, NCCL env, UFM/EVPN state) rather than the work they are refusing.
4. **Record.** The hand-off is logged; the deferral contract is the standing agreement that makes the hand-off non-negotiable.

### 2.5 Edge cases the contract must name

- **Collective library performance.** AI Network Engineer owns the fabric but not NCCL internals. The contract says they provide fabric-aware tuning inputs and reproducible fabric evidence; they do not own `NCCL_*` env-var selection for the workload.
- **GPUDirect Storage.** Crosses PCIe (host), the NIC (fabric team), and the storage target (storage team). The contract names a shared on-call rotation for GDS incidents and specifies who leads based on the failing component.
- **Firmware updates.** Switch and NIC firmware are owned by the AI Network Engineer. Host OS and GPU driver are not.
- **Secrets, image signing, admission control.** Deferred to security/platform even when they fail on a fabric node.

## Implementation

To produce the contract:

1. **Draft the three-column role map** (section 2.2) first; verify every row lives in exactly one column before moving on.
2. **Convert the map into the deferral table** (section 2.3). Each trigger must have one primary owner; co-ownership is reserved for the short list (GPUDirect Storage incidents, firmware CVEs).
3. **Cross-check against the organization's actual on-call RACI.** If a row contradicts the current paging policy, close the gap before publishing — do not ship a contract that pages the wrong team.
4. **Replay recent cross-team incidents through the table.** A row that misroutes a real page is wrong; adjust the contract, not the retrospective.
5. **Publish into the on-call runbook** so the contract becomes the paging routing table rather than a design document; schedule a quarterly review to keep it current as teams and products change.

## 3. Validation steps

1. **Every row in the map falls into exactly one column** (owns / contributes / defers). No row is in two columns.
2. **Every trigger in the deferral table maps to exactly one primary owner.** Co-ownership is an escalation pattern, not the default.
3. **Collective libraries, GPU fabric, filesystem internals, and model tuning are not in the "owns" column.**
4. **Front-end / management, identity, and corp DNS are not in the "owns" or "contributes" columns.**
5. **At least one shared / co-owned row exists** (realistic orgs always have one — typically GPUDirect Storage or firmware CVEs).
6. **The contract converts into on-call routing.** For each row the learner can state "paging policy: primary = X, secondary = Y, suppressions = Z."
7. **The contract names what the role contributes rather than what it refuses.** Deferral is routing, not avoidance.

## 4. Rubric / review checklist

| Criterion | 0 — missing | 1 — partial | 2 — complete |
|---|---|---|---|
| Three-column structure (owns / contributes / defers) | Missing columns or a single flat list | Columns present but overlapping items | Clean partition; no row in two columns |
| Back-end RDMA fabric is clearly owned | Ambiguous | Mentioned | Explicitly owned with sub-items (physical, transport, NIC side) |
| Storage fabric vs. storage filesystem split | Not drawn | Drawn but conflated | Fabric owned, filesystem deferred, GDS called out as shared |
| Collective library stack placed under "contributes" | Placed as "owns" or missing | Mentioned without boundary | Explicit "provide fabric evidence / tuning hints, do not own NCCL knobs" |
| Front-end / management / identity deferred | Owned by the role | Mentioned ambiguously | Explicitly deferred |
| Deferral table converts into on-call routing | Not present | Table present but no primary owner per trigger | Each trigger → one primary owner + fabric-team role |
| Shared / co-owned items explicitly called out | None | One mentioned | At least one with a co-ownership protocol |
| Tone is routing, not refusing | "Not my job" framing | Mixed | Framed as contribution and hand-off |

**Passing bar:** ≥ 11 / 16 and no column-partition row scored 0.

## 5. Common mistakes

- **Treating "fabric" as only the switches.** NIC-side ownership is non-negotiable; without it, incident triage stalls at the host boundary.
- **Claiming the collective library.** NCCL/RCCL tuning sits with the workload / ML-systems team; the fabric team contributes evidence and knobs, not ownership.
- **Owning the filesystem.** Storage fabric and filesystem semantics are different roles with different skill sets.
- **Owning the front-end network.** This is a classic over-scope. Management/front-end is a different blast domain with different change-management rules.
- **Co-owning everything.** If every row is "shared," there is no contract. Co-ownership is reserved for a small list (firmware CVEs, GDS).
- **Writing deferral as refusal.** A deferral that only says "not my job" fails in practice. The contract must specify what the fabric team contributes to the hand-off.
- **No on-call routing.** A contract that cannot be converted into paging rules is aspirational, not operational.

## 6. References

- **NIST AI Risk Management Framework.** Framing for accountability, roles, and documented hand-offs in AI system operation. <https://www.nist.gov/itl/ai-risk-management-framework>
- **OWASP ML Security Top 10.** Reference for multi-tenant isolation and infrastructure-layer threats that cross between fabric, platform, and security ownership. <https://owasp.org/www-project-machine-learning-security-top-10/>
- **MITRE ATLAS.** Threat model showing where fabric-layer controls intersect with model-layer controls; useful when drawing the security co-ownership row. <https://atlas.mitre.org/>
- **IBTA / IEEE 802.1 / UEC** (as per [[exercise-02-ib-vs-rocev2-vs-uec-decision-drill]]) — ground the "fabric NIC + transport" ownership statements in the actual standards the role operates against.
- Local organization run books, on-call rotations, and RACI tables — the deferral contract must match them; if it does not, close the gap before publishing. Confirm each deferral row against the organization's actual on-call policy and RACI before adopting this contract as operational.
