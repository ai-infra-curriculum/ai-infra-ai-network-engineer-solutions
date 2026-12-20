# exercise-05: MITRE ATLAS → Fabric Control Crosswalk — Solution

## 1. Solution overview

MITRE ATLAS (*Adversarial Threat Landscape for Artificial-Intelligence
Systems*) is MITRE's living catalogue of adversary tactics and
techniques against AI systems, published at <https://atlas.mitre.org>.
ATLAS follows the ATT&CK format: a matrix of 14 tactics (Reconnaissance
through Impact) populated with techniques (`AML.T####`) and
sub-techniques, each with a description, procedure examples, and
suggested mitigations.

The exercise asks the learner to build a *crosswalk*: for a defined
subset of ATLAS techniques relevant to an AI fabric, identify which
fabric-level control(s) materially affect the technique's success,
distinguish *prevent* from *detect*, and declare the residual gap. The
output is a table plus the gap register.

Scope boundaries:

- The crosswalk covers techniques whose kill chain crosses the
  *fabric* — i.e., techniques that require network reach, span a
  tenant boundary, touch a shared storage path, or exfiltrate over
  the wire. ATLAS techniques that are purely in-process (e.g.,
  evasion via adversarial input crafted on the user's own GPU) do
  not have a fabric control and are explicitly out of scope.
- Fabric controls cited are those built in earlier mod-110 exercises:
  MACsec (ex-01), pKey/VRF tenant isolation (ex-02), DPU trust
  boundary (ex-03), the SP 800-207 model (ex-04). Observability
  signals come from mod-109.
- ATLAS technique IDs and names evolve. The worked crosswalk below
  uses IDs valid at the time of the module's reference. Learners are
  expected to verify each ID is still current at submission time via
  <http://web.archive.org/web/20231227104237/http://web.archive.org/web/20231227104237/https://atlas.mitre.org/techniques/>.

## 2. Implementation — worked crosswalk

### 2.1 Scoping — selecting the in-scope techniques

ATLAS tactics most often implicated by the fabric:

- `AML.TA0002 Reconnaissance` — the attacker is trying to learn the
  cluster topology, software versions, or exposed services.
- `AML.TA0003 Resource Development` — the attacker is pre-positioning
  infrastructure, including compromised accounts that would have
  fabric access.
- `AML.TA0004 Initial Access` — the attacker is getting onto a tenant
  node.
- `AML.TA0007 Discovery` — the attacker has landed and is mapping the
  reachable fabric.
- `AML.TA0008 Collection` — the attacker is reading training data or
  model artefacts in the fabric.
- `AML.TA0009 Exfiltration` — the attacker is moving artefacts out.
- `AML.TA0010 Impact` — including training-time denial via fabric
  congestion.

Pick two techniques per tactic as the worked subset; the full matrix
is too long to cover line-by-line and a representative subset is the
expected deliverable. The selection below is defensible; learners may
substitute with reason.

### 2.2 Crosswalk table

For each technique:

- **Prevent**: a control that prevents the technique from succeeding on
  the fabric.
- **Detect**: a signal that reveals the technique in progress.
- **Residual gap**: what the fabric cannot stop on its own.

| ATLAS ID | Technique name (per atlas.mitre.org) | Fabric *prevent* | Fabric *detect* | Residual gap |
| --- | --- | --- | --- | --- |
| AML.T0000 | ML Model Reconnaissance (public descriptions) | n/a — public info | n/a | Out of fabric scope; policy control on model publication |
| AML.T0006 | Active Scanning | Egress-filter on tenant VRF blocks outbound scans to non-contract targets (ex-02) | sFlow / IPFIX flow-rate anomaly on tenant representor (ex-03 observability) | Scans internal to the tenant's own pKey/VRF |
| AML.T0010 | ML Supply Chain Compromise: Model | n/a — supply-chain | DPU attestation delta on image change (ex-03) | Pre-attestation window; model-layer signing not a fabric concern |
| AML.T0012 | Valid Accounts | DPU boundary blocks host-root from reconfiguring fabric (ex-03); operator accounts short-lived SVIDs (ex-04) | Fabric controller audit log of config changes; SOC on operator-account signals | Insider operator abuse remains |
| AML.T0016 | Obtain Capabilities | n/a | n/a | Out of fabric scope |
| AML.T0020 | Poison Training Data | Storage-fabric write path pinned to the tenant's VRF/pKey (ex-02) means cross-tenant write is dropped at the leaf | Storage-array audit; `OutPktsOK` of storage-fabric MACsec on inter-site datasets | Within-tenant insider poisoning |
| AML.T0024 | Exfiltration via ML Inference API | Egress ACL on tenant VRF restricts inference-API destination list | Flow-byte anomaly on tenant representor; MACsec counter asymmetry | Allowed-list exfiltration ride-along |
| AML.T0025 | Exfiltration via Cyber Means | Egress ACL + DPI-less drop of non-contract flows (ex-03); MACsec on DCI confounds passive exfil (ex-01) | Volume anomaly on tenant representor; new-destination SYN flag | Authenticated low-and-slow exfil |
| AML.T0029 | Denial of ML Service | PFC / ETS QoS pins tenant SL/priority so one tenant cannot exhaust the compute fabric (ex-02); DPU `tc-policy=skip_sw` denies slow-path exhaustion (ex-03) | SM sweep latency, SHARP tree health, NCCL step-time jitter (mod-109) | In-tenant resource contention |
| AML.T0031 | Erode ML Model Integrity | n/a — model-layer | n/a | Out of fabric scope |
| AML.T0034 | Cost Harvesting | Storage-fabric egress ACL + cost-per-byte alert on DCI MACsec counters | Egress counter rate on DCI | None, fabric-side; billing control is upstream |
| AML.T0040 | ML Model Inference API Access (unauthorised) | PEP at DPU denies out-of-contract flows to the inference VF (ex-03); mTLS to the API | Fabric controller ingress log; DPU drop counter | Allowed-caller abuse |
| AML.T0043 | Craft Adversarial Data | n/a — model-layer | n/a | Out of fabric scope |
| AML.T0047 | ML-Enabled Product or Service | n/a | n/a | Out of fabric scope |
| AML.T0048 | External Harms (reputation, fin, user, societal) | n/a — outcome-level | n/a | Out of fabric scope |

Rows marked "n/a" are kept in the crosswalk on purpose. A crosswalk
that only lists techniques with a fabric control hides the fact that
most ATLAS tactics route around the fabric entirely; naming the gaps
is how the AI-platform team knows what *other* controls are needed.

Before submission, re-verify every `AML.T####` ID in the table above
against <http://web.archive.org/web/20231227104237/http://web.archive.org/web/20231227104237/https://atlas.mitre.org/techniques/>, because atlas.mitre.org
updates the matrix on a rolling basis and IDs can be split, renamed,
or retired between curriculum revisions.

### 2.3 Prevent-vs-detect balance

For each technique in §2.2 the crosswalk must explicitly state which
controls *prevent* and which *detect*. In mature fabrics prevent
dominates for intra-fabric motion (pKey/VRF, DPU PEP) and detect
dominates for cross-boundary egress (counters, flow-byte anomalies).

A per-tactic summary the learner must include:

- **Reconnaissance (TA0002)**: dominated by *detect* — tenant
  reconnaissance of the public internet is normal and the fabric
  can't prevent it, but anomalous flow rates to new destinations are
  the right signal.
- **Initial Access (TA0004)**: dominated by *prevent* — tenant
  compute must never be reachable from the public internet except
  through the orchestrator's authenticated path; DPU + VRF close
  this.
- **Discovery (TA0007)**: *prevent* via pKey/VRF (an attacker inside
  Tenant A cannot ARP/SA-sweep Tenant B); *detect* via SA-query
  rate if the attacker is inside the tenant.
- **Collection / Exfiltration (TA0008 / TA0009)**: *detect*-first —
  prevent rules can be too strict for research workloads; byte-rate
  and destination-anomaly signals are the backstop.
- **Impact (TA0010)**: *prevent* via QoS isolation; *detect* via
  NCCL / SHARP step-time regression gates.

### 2.4 Gap register (output artefact)

Produce a gap register listing every "Residual gap" cell from §2.2,
with an owning team and a mitigation plan that is *not* in the
fabric. Example rows:

| ATLAS tactic | Residual gap | Non-fabric mitigation | Owner |
| --- | --- | --- | --- |
| AML.TA0007 Discovery | Within-tenant reconnaissance | Workload-level ACL, service-mesh policy | Platform team |
| AML.TA0009 Exfiltration | Authenticated low-and-slow exfil | DLP, model-watermarking, API-key quotas | Model-security team |
| AML.TA0010 Impact | In-tenant resource contention | Tenant-level cgroup/GPU quota | Platform team |

The point of the register is to make it clear that the fabric is a
necessary but not sufficient part of the ATLAS defence, and to keep
work moving on the controls that live elsewhere.

### 2.5 How the crosswalk connects to other frameworks

To avoid duplicating controls:

- NIST AI RMF 1.0 §GOVERN and §MAP capabilities subsume the
  governance half of ATLAS mitigations. The fabric crosswalk feeds
  the MAP function with a concrete control inventory.
- OWASP ML Top 10 entries most relevant to the fabric:
  - ML02:2023 *Data Poisoning* ↔ ATLAS AML.T0020.
  - ML05:2023 *Model Theft* ↔ ATLAS AML.T0024/T0025.
  - ML06:2023 *AI Supply Chain Attacks* ↔ ATLAS AML.T0010.
  Use OWASP entries to frame risk to non-fabric stakeholders; use
  ATLAS entries to frame the adversarial procedure and map to
  controls.
- SP 800-207 tenets (ex-04) indicate *which* fabric control you are
  relying on for each ATLAS detect/prevent row. A crosswalk that
  does not reference back to a SP 800-207 tenet is harder to defend
  under enterprise review.

### 2.6 Keeping the crosswalk alive

MITRE updates the ATLAS matrix. Operational practice:

- Re-pull `http://web.archive.org/web/20231227104237/http://web.archive.org/web/20231227104237/https://atlas.mitre.org/techniques/` quarterly; diff
  against the prior pull; add new techniques to the crosswalk with a
  prevent/detect/gap row, even if "n/a" in all three.
- Any time a new fabric control ships (a new PSP deployment, a new
  DPU attestation pipeline), re-run every row that previously had a
  residual gap closed by that control.
- Any time an incident report attributes a finding to an ATLAS
  technique, confirm the crosswalk has a current prevent/detect for
  that technique and update it if the incident proved the control
  wrong.

## 3. Validation steps

A submission is valid if the evaluator can see all of:

1. A technique table covering at least two techniques per in-scope
   ATLAS tactic (so ≥ 14 techniques total), with *prevent*,
   *detect*, and *residual gap* columns filled in.
2. Every row's control is specific (named counter, named config,
   named PEP). A row that says "Zero Trust" without naming the
   enforcement point does not count.
3. A per-tactic prevent-vs-detect summary paragraph (§2.3).
4. A gap register (§2.4) with an owner outside the fabric team for
   every residual gap, and a non-fabric mitigation named.
5. A short paragraph (§2.5) tying the crosswalk back to NIST AI RMF,
   OWASP ML Top 10, and SP 800-207, so the deliverable is not an
   isolated artefact.
6. A maintenance plan (§2.6) stating when the crosswalk is refreshed.
7. Citations by ATLAS technique ID; every ID that appears is
   verifiable on atlas.mitre.org at submission time. Any ID the
   submitter is not confident about must be re-checked against the
   live ATLAS techniques index before merge.

## 4. Rubric / review checklist

| # | Criterion | Weight |
| - | --- | --- |
| R1 | Technique table covers ≥ 14 ATLAS techniques across ≥ 7 tactics. | 20% |
| R2 | Each row names a specific fabric control (not "ZT" or "monitoring"). | 20% |
| R3 | *Prevent* vs *detect* explicitly labelled per row. | 15% |
| R4 | Residual gap per row names a non-fabric mitigation and owner. | 15% |
| R5 | Prevent-vs-detect summary paragraph present and accurate. | 10% |
| R6 | Cross-reference to NIST AI RMF, OWASP ML Top 10, and SP 800-207 included. | 10% |
| R7 | Maintenance / refresh cadence stated. | 10% |

Pass bar: ≥ 70% total *and* R1 and R2 both scored.

## 5. Common mistakes

- **Mapping every ATLAS technique to a fabric control.** Most ATLAS
  techniques are model- or data-layer; forcing a fabric mapping
  makes the crosswalk look complete while hiding the real gaps.
- **Skipping "n/a" rows.** A crosswalk that only lists mitigable
  techniques misses the critical insight — fabric is only part of the
  defence. The gap register exists to make that explicit.
- **Treating "monitoring" as a control.** A detect row must name the
  counter or flow signal. "We monitor the fabric" is not a valid
  entry.
- **Mapping AML.T0020 (Data Poisoning) to MACsec.** MACsec protects
  one wire hop; it does not stop an authorised writer from poisoning
  the training set. VRF/pKey tenant-write isolation is the fabric
  control; the within-tenant case is explicitly a residual gap.
- **Treating AML.T0029 (Denial of ML Service) as a generic DDoS
  control.** Inside an AI fabric the dominant impact is step-time
  regression, not link saturation; QoS (PFC/ETS/SL) and NCCL
  step-time telemetry are the controls, and the crosswalk should
  say so.
- **Stale ATLAS IDs.** MITRE adds, splits, and renames techniques.
  Submit with every ID re-verified against the live ATLAS techniques
  index; anything unverified is called out in the PR description so
  the reviewer can block the merge.
- **Mixing ATT&CK IDs with ATLAS IDs.** ATT&CK (`T####`) is the
  enterprise matrix; ATLAS uses `AML.T####`. Keep them distinct.

## 6. References

- MITRE ATLAS matrix (primary source for technique IDs and names):
  <http://web.archive.org/web/20240207065752/http://web.archive.org/web/20240207065752/https://atlas.mitre.org/matrices/ATLAS/>
- MITRE ATLAS techniques index:
  <http://web.archive.org/web/20231227104237/http://web.archive.org/web/20231227104237/https://atlas.mitre.org/techniques/>
- MITRE ATLAS tactics index:
  <http://web.archive.org/web/20231227104221/http://web.archive.org/web/20231227104221/https://atlas.mitre.org/tactics/>
- MITRE ATLAS case studies (procedure examples cited in §2.2):
  <http://web.archive.org/web/20240308161515/http://web.archive.org/web/20240308161515/https://atlas.mitre.org/studies/>
- NIST AI RMF 1.0, *AI Risk Management Framework*, January 2023:
  <https://www.nist.gov/itl/ai-risk-management-framework>
- NIST AI 100-2 E2023, *Adversarial Machine Learning: A Taxonomy
  and Terminology of Attacks and Mitigations*:
  <https://csrc.nist.gov/pubs/ai/100/2/e2023/final>
- OWASP, *Machine Learning Security Top 10* v0.3:
  <https://owasp.org/www-project-machine-learning-security-top-10/>
- NIST SP 800-207, *Zero Trust Architecture* (used for mapping the
  fabric control to a ZT tenet alongside the ATLAS row, per §2.5):
  <https://csrc.nist.gov/pubs/sp/800/207/final>
- MITRE ATT&CK for Enterprise (adjacent framework; the crosswalk
  must not confuse ATT&CK and ATLAS IDs):
  <https://attack.mitre.org/>

<!-- Source-policy note: ATLAS is the primary authority for the
technique catalogue; it is an official project of MITRE and is in the
approved-sources list for this module. OWASP ML Top 10 and NIST
AI RMF are used only to label adjacent risks or to anchor the
cross-reference paragraph. SP 800-207 is cited because every fabric
control cell in §2.2 traces back to a ZT tenet in exercise-04. -->
