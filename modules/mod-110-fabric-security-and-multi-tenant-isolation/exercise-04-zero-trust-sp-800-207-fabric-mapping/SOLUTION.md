# exercise-04: Zero Trust (SP 800-207) + CISA CSI Fabric Mapping — Solution

## 1. Solution overview

NIST SP 800-207 defines *Zero Trust Architecture* (ZTA) as an approach
in which trust is never granted implicitly by network location; every
access decision is made per request, informed by posture signals, and
mediated by a Policy Enforcement Point (PEP) that consults a Policy
Decision Point (PDP). CISA's Cybersecurity Information Sheet
"Embracing a Zero Trust Security Model" (August 2021, joint with NSA)
gives operational guidance aligned to the same model. CISA's
Zero Trust Maturity Model (ZTMM v2.0, published 2023-04) further
decomposes ZT into five *pillars*: Identity, Devices, Networks,
Applications and Workloads, and Data, each cutting across three
cross-cutting capabilities: Visibility and Analytics, Automation and
Orchestration, Governance.

The exercise asks the learner to produce a *fabric mapping*: for each
of the seven SP 800-207 tenets and for each of the five CISA ZTMM
pillars, identify which fabric-level control satisfies it, at what
maturity level, and where the gap is. This is a design / audit
exercise, not an implementation exercise; the deliverable is a
two-sheet mapping with supporting rationale.

Scope boundaries:

- The mapping is scoped to the AI fabric (compute fabric, storage
  fabric, DCI, tenant isolation, management plane). Identity-provider
  and SOC controls are called in by reference where they close a
  pillar; they are not re-implemented here.
- "Maturity level" uses the CISA ZTMM v2.0 four-level scale
  (Traditional, Initial, Advanced, Optimal). The worked answer below
  places a well-engineered modern AI fabric at *Initial*→*Advanced*
  for most pillars, consistent with the state of the art documented in
  the other mod-110 exercises.

## 2. Implementation — worked mapping

### 2.1 SP 800-207, §2.1 — the seven tenets

The seven ZT tenets in SP 800-207 §2.1 and their fabric mapping:

| # | Tenet (abbreviated from SP 800-207 §2.1) | Fabric control that satisfies it | Where implemented in this curriculum |
| - | --- | --- | --- |
| 1 | "All data sources and computing services are considered resources." | Every tenant VF/SF, every pKey, every storage LUN is enumerated as a resource in the fabric inventory with an owner tag. | mod-110 ex-02 (pKey/VRF), mod-108 (storage), mod-109 (observability tagging) |
| 2 | "All communication is secured regardless of network location." | MACsec on untrusted link segments; IPsec or application TLS for end-to-end; RoCE PSP or application-layer AES for GPU-direct flows that cross trust zones. | mod-110 ex-01 (MACsec) |
| 3 | "Access to individual enterprise resources is granted on a per-session basis." | Per-job SR-IOV / SF provisioning by the scheduler with SF lifetime tied to the job; pKey membership issued and revoked by OpenSM on job boundaries, not once per tenant onboarding. | mod-111 (scheduler integration), mod-110 ex-02/03 |
| 4 | "Access to resources is determined by dynamic policy — including the observable state of client identity, application/service, and the requesting asset — and may include other behavioural and environmental attributes." | Admission into the fabric requires: tenant RBAC claim (identity), DPU attestation state (asset), RoCE/IB signed ACL (service). PDP is the platform control-plane (e.g., Kubernetes admission + a fabric-policy controller). | mod-110 ex-03 (DPU attestation), mod-111 (admission) |
| 5 | "The enterprise monitors and measures the integrity and security posture of all owned and associated assets." | Continuous integrity signal from TPM-based measured boot on DPUs; SM audit of pKey tables; EVPN RT audit; nvidia-fs / MACsec counter deltas feed the SIEM. | mod-110 ex-03 (attestation), mod-109 (telemetry) |
| 6 | "All resource authentication and authorization are dynamic and strictly enforced before access is allowed." | AuthN: SPIFFE/SPIRE node attestation on DPUs; mTLS for control-plane APIs. AuthZ: fabric policy controller renders per-flow TC flower rules just-in-time; `tc-policy=skip_sw` forces fail-closed. | mod-110 ex-03 (DPU PEP) |
| 7 | "The enterprise collects as much information as possible about the current state of assets, network infrastructure, and communications and uses it to improve its security posture." | gNMI / sFlow / telemetry streaming from every switch; `nvidia-fs`, MACsec, PFC, ECN counters joined with tenant identity in the observability stack; red-team drills (exercise-02, exercise-05) exercise the controls. | mod-109 (telemetry), mod-110 ex-02/05 |

Every row must identify (a) the specific control object (a config
file, a counter, a controller), (b) where it is enforced, and (c) how
its absence would be detected. A mapping that stops at "we use mTLS"
without naming the issuer, the rotation cadence, and the fail-closed
behaviour is not a passing answer.

### 2.2 SP 800-207, §3 — deployment variants

SP 800-207 §3 defines three ZTA deployment models the fabric engineer
must pick between (or combine):

- **Enhanced identity governance** (ID-driven): identity is the primary
  trust axis; network location is irrelevant.
- **Micro-segmentation**: PEPs are placed close to each resource
  (e.g., a DPU in front of every host; a leaf-switch ACL per tenant
  VF).
- **Network infrastructure and software-defined perimeters (SDP)**:
  overlay tunnels only form after policy evaluation; the underlay is
  invisible until a session is authorised.

For an AI fabric the pragmatic combination is:

- Identity governance covers the *operator* plane (who can change
  partition membership, who can push a DPU image).
- Micro-segmentation covers the *tenant* plane (DPU + pKey/VRF +
  MACsec per segment).
- SDP covers the *inter-DC* and tenant→management paths where an
  overlay (WireGuard, IPsec, QUIC) is formed per session.

Map each AI-fabric trust zone to the model that fits best; the
deliverable must justify why.

### 2.3 CISA ZTMM v2.0 — five pillars

Per-pillar mapping for an AI fabric. The maturity target is written
as `current → target` using the CISA v2.0 levels:
*Traditional* < *Initial* < *Advanced* < *Optimal*.

**Identity.**
- Fabric-side control: SPIFFE IDs issued to each DPU; per-tenant
  SPIFFE IDs issued to each workload VF/SF; operator identities
  federated from the enterprise IdP via OIDC into the fabric
  controller.
- Maturity: *Initial → Advanced*. Advanced requires every
  identity to be short-lived (≤ 24 h SVID rotation), tied to posture,
  and auditable to the request. *Optimal* additionally requires
  continuous, risk-based authentication; fabric does not reach that
  on its own.
- Gap to call out: shared "admin" keys for OpenSM or for the DPU
  BMC. Replace with per-operator SSH certificates with short TTLs.

**Devices.**
- Fabric-side control: DPU measured boot + TPM-sealed disk
  encryption; HCA / NIC firmware pinning with signed update path;
  switch image signing (SONiC `sonic-buildimage` secure boot or
  vendor equivalent).
- Maturity: *Initial → Advanced*. Advanced requires continuous
  attestation (not one-shot at boot). CISA ZTMM Devices pillar
  §"Policy Enforcement & Compliance Monitoring" names exactly this.
- Gap: switches without secure-boot, or DPUs where attestation runs
  at boot but is not re-checked when the image is remotely updated.

**Networks.**
- Fabric-side control: pKey/VRF tenant isolation (ex-02), MACsec on
  untrusted links (ex-01), DPU as PEP (ex-03), RoCEv2 PSP where
  supported for in-flight encryption on the compute fabric, PFC/ETS
  QoS mapped to tenant SL/priority.
- Maturity: *Initial → Advanced*. Advanced requires ingress/egress
  micro-segmentation enforced in-fabric; PSP or MACsec in-use
  everywhere, not just inter-DC.
- Gap: the compute fabric itself typically runs unencrypted RoCE/IB
  intra-DC. Policy here is explicit: the intra-DC fabric has a
  defined physical trust boundary (locked racks, OOB-managed
  switches) and *that boundary is the mitigation*; moving to RoCE
  PSP end-to-end is the upgrade path.

**Applications and workloads.**
- Fabric-side control: workload admission binds tenant identity to
  a specific SF/VF, pKey, and VRF before any training job can open
  a socket; NCCL and collective libraries only see the SFs the
  scheduler granted; DPU rejects any out-of-contract flow.
- Maturity: *Initial → Advanced*. Advanced requires per-workload
  authorisation at every hop, which the DPU-mode flow-table
  enforcement provides.
- Gap: cluster debug paths (jump hosts, NFS-based home dirs) that
  bypass the tenant-scoped SFs. Fence them to an operator VRF.

**Data.**
- Fabric-side control: dataset and checkpoint flows ride tenant VRF
  or pKey; storage-fabric MACsec / RDMA encryption where the
  storage array supports it; checkpoints written only via
  authenticated cuFile handles (mod-108).
- Maturity: *Initial*. Advanced requires DLP-style inspection on
  data flows; most AI fabrics do not inspect RDMA payloads for
  obvious performance reasons. State this explicitly.
- Gap: checkpoint-at-rest encryption on storage arrays. Not a
  fabric control; call it in by reference.

**Visibility and Analytics** (cross-cutting).
- gNMI/OpenConfig streaming + nvidia-fs, MACsec, PFC counters
  joined with tenant identity (from mod-109). *Initial → Advanced*
  once tenant-tagged telemetry is in place with retention.

**Automation and Orchestration** (cross-cutting).
- Fabric policy controller renders TC-flower / OpenSM / BGP EVPN
  config just-in-time from tenant manifests; drift from manifest is
  alarmed. *Initial → Advanced* if render is Git-ops'd and audited.

**Governance** (cross-cutting).
- Fabric change management (who can change `partitions.conf`, who
  can roll a DPU image) is under separation-of-duties with a dual
  approval. *Initial → Advanced* when every merged change is tied to
  an approval record.

### 2.4 Maturity worksheet (template)

Learners must fill a 12-row worksheet (7 tenets + 5 pillars) with
these columns:

| # | Tenet / Pillar | Current control | Gap | Owner | Target maturity | Measured by |

Example row:

| 2 | SP 800-207 Tenet 2 — all comms secured | MACsec XPN-256 on DCI (ex-01); intra-DC IB/RoCE plaintext (physical boundary) | RoCE PSP not deployed; no app-layer confidentiality for GPU direct | Fabric lead | Advanced | `OutPktsEncrypted` on DCI + physical audit for intra-DC |

### 2.5 Explicit non-goals and residual risk

An honest mapping names what ZT does *not* give the AI fabric:

- ZT does not prevent an authorised tenant from exfiltrating a model
  checkpoint over its own contract paths; that is model-theft
  (OWASP ML05:2023) and belongs to data-side controls.
- ZT does not make the operator trust principal untrusted. A
  compromised fabric operator defeats the DPU boundary. Separation
  of duties and audit mitigate but do not eliminate this risk.
- ZT cannot be bolted onto an existing fabric without a measured-boot
  baseline. If switches or DPUs don't have a trusted boot, the
  Devices pillar is stuck at *Traditional* regardless of other work.

## 3. Validation steps

A submission is valid if the evaluator can see all of:

1. A 7-row tenet mapping with each row naming (a) the specific control
   object, (b) where it is enforced, (c) how the control's absence
   would be detected.
2. A statement of which SP 800-207 §3 deployment model applies to
   which fabric trust zone.
3. A 5-row pillar mapping (CISA ZTMM v2.0) with `current → target`
   maturity levels and the single highest-priority gap per pillar.
4. The 12-row maturity worksheet filled with current controls, gaps,
   owner, target maturity, and the measurement that would show
   movement.
5. A paragraph of explicit residual risks (per §2.5): what is out of
   scope of fabric ZT, named by the right threat model
   (OWASP ML Top 10 or ATLAS entry).
6. Citations to SP 800-207 by section number and to CISA ZTMM by
   pillar name. A mapping that quotes a tenet without pointing to the
   section is not citable.

## 4. Rubric / review checklist

| # | Criterion | Weight |
| - | --- | --- |
| R1 | All 7 SP 800-207 tenets mapped, each with a named control object. | 25% |
| R2 | SP 800-207 §3 deployment model(s) chosen and justified for each fabric trust zone. | 10% |
| R3 | All 5 CISA ZTMM v2.0 pillars mapped, each with a `current → target` maturity. | 20% |
| R4 | Maturity worksheet complete (12 rows: 7 tenets + 5 pillars) with a measured signal per row. | 15% |
| R5 | Gaps are specific (name the counter, config file, controller), not generic. | 10% |
| R6 | Residual-risk paragraph names at least two risks fabric ZT does not cover, with the correct threat framework entry. | 10% |
| R7 | Citations include SP 800-207 by section and CISA ZTMM by pillar; no fabricated section numbers. | 10% |

Pass bar: ≥ 70% total *and* R1 and R3 both scored.

## 5. Common mistakes

- **Mapping a tenet to "we use TLS" without naming the issuer,
  rotation cadence, or fail-closed behaviour.** That satisfies Tenet 2
  on paper but not in practice.
- **Claiming *Optimal* maturity for the Network pillar.** Optimal
  requires per-session authorisation of every packet with
  continuous risk evaluation; fabric telemetry is not usually at
  that latency. *Advanced* is the honest ceiling for most AI
  fabrics today.
- **Treating physical security as a stand-in for ZT.** "The rack is
  locked" is a valid mitigation for intra-DC plaintext — state it
  explicitly rather than ignoring the plaintext.
- **Skipping Tenet 5 (posture) because switches don't do attestation.**
  The DPU does; measured boot on the DPU closes the loop for the
  hosts behind it. Say so.
- **Ignoring the governance cross-cutting.** Fabric ZT without
  separation-of-duties on `partitions.conf` or on DPU image pushes
  is not ZT; the operator is a single point of trust.
- **Conflating the CISA ZTMM pillar "Networks" with everything on
  the wire.** Pillar scope in ZTMM v2.0 includes segmentation and
  encryption; data at rest is in the Data pillar and is out of
  fabric scope — call it in by reference rather than claiming it.
- **Pointing to NCCL encryption as a ZT control.** There is no
  standards-tracked NCCL in-flight encryption yet (as of the
  reference point of this exercise). Use RoCE PSP, MACsec, or an
  overlay (IPsec/WireGuard) and name the one actually deployed.
  Re-check the current NCCL release notes before submission; if a
  future NCCL ships in-transit encryption, treat it as additive to
  the fabric control, not a replacement.

## 6. References

- NIST SP 800-207, *Zero Trust Architecture* (Rose, Borchert, Mitchell,
  Connelly), 2020:
  <https://csrc.nist.gov/pubs/sp/800/207/final>
- NIST SP 800-207A, *A Zero Trust Architecture Model for Access
  Control in Cloud-Native Applications in Multi-Location Environments*,
  2023: <https://csrc.nist.gov/pubs/sp/800/207/a/final>
- CISA/NSA, *Embracing a Zero Trust Security Model* (Cybersecurity
  Information Sheet, August 2021):
  <https://www.cisa.gov/resources-tools/resources/embracing-zero-trust-security-model>
- CISA, *Zero Trust Maturity Model* v2.0, April 2023:
  <https://www.cisa.gov/zero-trust-maturity-model>
- DoD, *Zero Trust Reference Architecture* v2.0, July 2022 (for the
  pillar-level decomposition that CISA ZTMM aligns to):
  <https://dodcio.defense.gov/Library/>
- NIST AI RMF 1.0, *AI Risk Management Framework*, January 2023
  (used in §2.5 for AI-system-specific residual-risk framing):
  <https://www.nist.gov/itl/ai-risk-management-framework>
- MITRE ATLAS matrix (adjacent framework referenced in §2.5 and
  exercise-05): <http://web.archive.org/web/20240207065752/http://web.archive.org/web/20240207065752/https://atlas.mitre.org/matrices/ATLAS/>
- OWASP Machine Learning Security Top 10 v0.3 (adjacent framework for
  AI-side residual risks in §2.5):
  <https://owasp.org/www-project-machine-learning-security-top-10/>

<!-- Source-policy note: SP 800-207 and the CISA Zero Trust publications
above are the authoritative sources for the mapping. OWASP ML Top 10,
MITRE ATLAS, and NIST AI RMF are used only to label residual risks
that fall *outside* the fabric control surface; those labels must not
be presented as fabric controls themselves. -->
