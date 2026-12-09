# exercise-04 — QoS Traffic-Class Mapping for an AI Pod — SOLUTION

## 1. Solution overview

The exercise is a design task: produce a **traffic-class map** for a typical
AI training pod — one that says, for every traffic type the pod carries,
which DSCP it uses, which 802.1p priority it rides, which switch traffic
class (TC) it maps to, whether PFC is enabled on that class, what ECN
profile applies, and which classes carry CNPs.

The deliverable is a table plus a narrated justification. A grader should
map a learner's submission onto the reference table in §2.2 and the
rationale in §2.3.

Why this exercise matters operationally: DCQCN (`exercise-02`) and
adaptive routing (`exercise-03`) both depend on the QoS map being correct.
CNPs on a PFC-enabled class is the single most common cause of production
RoCE pain; a correct map prevents it.

## 2. Worked answer or implementation

### 2.1 Design rules the mapping must satisfy

1. **One class per traffic type that has a distinct SLO.** Don't put
   control-plane traffic in the same class as RoCE bulk.
2. **PFC enabled only where losslessness is mandatory.** PFC is a blunt
   instrument; every PFC-enabled class is a potential head-of-line-blocking
   domain. Keep the set small (typically one or two classes).
3. **CNPs on a dedicated, non-PFC, high-priority class.** If CNPs can be
   paused, DCQCN cannot signal, and PFC storms become possible.
4. **Lossless classes get ECN marking profiles consistent with the DCQCN
   tune** (see `exercise-02`); lossy classes don't need ECN unless TCP in
   that class uses DCTCP/BBR.
5. **DSCP is the authoritative marking end-to-end.** 802.1p/PCP is a
   fallback for L2-only hops; set DSCP at the source and trust DSCP→TC
   mapping at every switch.
6. **TC 0 is best-effort.** Don't promote management traffic above RDMA.
7. **Reserve at least one class for burn-in / qualification traffic.**
   See `exercise-05` and the `mod-112` qualification material.

### 2.2 Reference traffic-class map

Eight TCs (standard for most AI-pod switches). Values are a **reference
recipe** — DSCP 26 for RoCE and DSCP 48 for CNP are long-standing
NVIDIA/Mellanox recommendations widely used in practice; the vendor's
current RoCE/QoS guide is the authoritative source for any production
deployment.

| TC | Purpose | Typical DSCP | 802.1p | PFC | ECN marking | Example traffic |
|---|---|---|---|---|---|---|
| **TC 7** | Network control + CNP | 48 (CS6) | 6 | **Off** | n/a | DCQCN CNPs, BFD, routing protocols |
| TC 6 | Cluster control plane | 46 (EF) | 5 | Off | n/a | Kubernetes API, SLURM/K8s scheduler, SM traffic |
| **TC 3** | RoCE bulk training | 26 (AF31) | 3 | **On** | On, DCQCN profile | NCCL/collective ops, RDMA WRITE/READ |
| TC 4 | Storage RDMA | 34 (AF41) | 4 | On (if storage requires lossless) | On | NVMe-oF/NFS-RDMA to the storage pod |
| TC 2 | Checkpoint / bulk I/O | 10 (AF11) | 2 | Off | Optional | Checkpoint upload/download over TCP or RDMA READ |
| TC 1 | Telemetry / observability | 8 (CS1) | 1 | Off | Optional | Prometheus scrape, streaming telemetry (gNMI/GPB) |
| TC 0 | Best-effort / management | 0 (BE) | 0 | Off | Off | SSH, image pull, misc management |
| TC 5 | Reserved / burn-in | 40 (CS5) | — | Off | Optional | Qualification workloads during fabric bring-up |

The RoCE row uses DSCP 26 (AF31) → 802.1p 3 because that is the long-standing
NVIDIA/Mellanox RoCEv2 default (see NVIDIA ConnectX / MLNX_OFED RoCE
configuration guidance, e.g. the `mlnx_qos --dscp2prio set,26,3` recipe).
Whether storage RDMA is run lossless on TC 4 is a per-pod choice; if the
storage pod does not require losslessness, leave PFC off on TC 4.

### 2.3 Rationale (must appear in the learner submission)

- **TC 7 / CNP must be lossless-safe without PFC.** CNPs are small,
  low-rate, and must never be paused. Giving them the highest priority with
  no PFC guarantees they get through even when TC 3 is PFC-paused upstream.
- **TC 3 (RoCE) is PFC-enabled and the DCQCN target.** The ECN marking
  profile (`Kmin`, `Kmax`, `Pmax`) from `exercise-02` lives on this class.
- **TC 4 (storage RDMA) is a separate PFC domain.** Keeping RoCE training
  and RoCE storage in **separate** classes means an incast on the storage
  fabric cannot pause training traffic and vice versa. If the pod does
  not actually run RDMA storage, make TC 4 best-effort TCP and leave PFC
  off.
- **TC 6 for cluster control plane** keeps scheduler traffic above
  training in priority but below CNP; it must never be PFC-enabled (a
  control-plane PFC pause would cascade into a cluster-management outage).
- **TC 2 for checkpoint bulk I/O** acknowledges that checkpoints are large
  but not latency-sensitive; they must be prevented from stealing RoCE
  bandwidth under contention.
- **TC 1 for telemetry** exists so that when the fabric is hot, the
  telemetry that lets you *see* that it's hot still gets through.
- **TC 0 for management** is the standard best-effort floor; nothing
  important runs here in steady state.
- **TC 5 reserved for burn-in** lets qualification tools stress specific
  classes without polluting production telemetry.

### 2.4 Mapping walk-through on a concrete switch

The learner should produce — for their target switch NOS — the
configuration snippet that implements the table in §2.2. Below is a
NOS-neutral pseudo-config so the grader can see the shape expected:

```
# Interface-ingress: trust DSCP
qos trust dscp

# Global DSCP→TC map (excerpt)
qos map dscp 26 to tc 3  # RoCE bulk
qos map dscp 34 to tc 4  # storage RDMA
qos map dscp 48 to tc 7  # CNP + network control
qos map dscp 46 to tc 6  # cluster control
qos map dscp 10 to tc 2
qos map dscp 8  to tc 1
qos map dscp 0  to tc 0

# PFC: enabled only on TC 3 and TC 4
priority-flow-control enable tc 3
priority-flow-control enable tc 4

# ECN / RED profile on TC 3 and TC 4
qos red profile roce   kmin X kmax Y pmax Z    # values from exercise-02
qos red profile store  kmin X kmax Y pmax Z
qos red attach tc 3 profile roce
qos red attach tc 4 profile store

# Buffer headroom for the two PFC-enabled classes
buffer pool lossless size <sized to BDP of longest path>
```

Platform-specific NOS translation:

- **NVIDIA Cumulus / SONiC on Spectrum**: `nv set qos roce` family of
  commands; DSCP→TC mapping in `qos.d` or SONiC YANG. Refer to the current
  NVIDIA Spectrum QoS guide.
- **Arista EOS**: `qos map` and `priority-flow-control` under the
  interface; `tx-queue` thresholds for WRED/ECN.
- **Cisco NX-OS**: `policy-map type qos` + `policy-map type queuing` +
  `priority-flow-control` under interface.
- **Broadcom / SONiC on Trident/Tomahawk**: SONiC YANG `qos_map`,
  `pfc_priority_queue_map`, `wred_profile`.

The learner's submission should replace the pseudo-config above with the
real command snippets for the NOS of the target pod, taken from that NOS's
current QoS configuration guide.

### 2.5 CNP class check (one-line smoke test)

After rolling the map out, verify in one command per switch:

```
show interface counters priority-flow-control | match tc7
# expected: 0 tx pauses, 0 rx pauses on tc7 — CNP must never be paused
```

If `tc7` shows any PFC pauses, the mapping is wrong (PFC accidentally
enabled on the CNP class). Roll back immediately.

## 3. Validation steps

- [ ] Every traffic type the pod actually runs is mapped to exactly one
      row in the table.
- [ ] PFC is enabled only on RoCE training and (if applicable) storage
      RDMA.
- [ ] CNP class is *not* PFC-enabled.
- [ ] DSCP marking is set end-to-end — origin NIC, every switch, destination
      NIC see the same DSCP.
- [ ] Across a load test, `tc7` PFC counters remain zero.
- [ ] Buffer-pool headroom sized for the PFC-enabled classes covers BDP of
      the longest path (`exercise-02` baseline).
- [ ] Control-plane (TC 6) traffic is observed to continue during a
      deliberate induced PFC-pause on TC 3 (isolation test).

## 4. Rubric or review checklist

| Dimension | Points | Pass criteria |
|---|---|---|
| Table completeness | 20 | All eight TCs defined; purpose, DSCP, PFC, ECN specified per row |
| PFC scoping | 15 | PFC enabled on ≤ 2 classes; justified |
| CNP class placement | 20 | CNP on dedicated non-PFC class above RoCE in priority |
| DSCP trust end-to-end | 10 | Statement that DSCP is the authoritative marking |
| Rationale | 15 | Narrated reason for each lossless/non-lossless choice |
| NOS config snippet | 10 | Concrete config for the target switch platform |
| Validation smoke test | 10 | One-command check that CNP class sees no PFC pauses |

## 5. Common mistakes

- **Putting CNP on the same class as RoCE.** The classic failure mode.
- **Enabling PFC on every class "just in case."** Multiplies the
  head-of-line-blocking surface. Keep it narrow.
- **Trusting 802.1p but not DSCP on L3 hops.** Routed hops strip the
  L2 header and the priority with it. DSCP survives.
- **Forgetting the control-plane class.** A production outage on a
  pod frequently starts with the scheduler not reaching the nodes;
  putting control plane above RoCE but below CNP avoids this.
- **Giving storage RDMA and training RoCE the same class.** Different
  burst profiles; they should not share a PFC domain.
- **Over-prioritising telemetry.** Telemetry above RDMA will cost you
  training throughput on hot fabrics. TC 1 is correct — above best-effort,
  below RDMA.
- **Hard-coding ECN values without reference to `exercise-02`.** The
  marking profile must be consistent with the DCQCN tune.

## 6. References

Primary / standards:

- IEEE 802.1Q-2018 / 802.1Qbb-2011 / 802.1Qaz-2011 — VLAN tagging,
  priority-based flow control, ETS/DCBX. Primary references for the L2
  semantics of this exercise.
- RFC 2474 — Definition of the Differentiated Services Field (DSCP).
- RFC 4594 — Configuration Guidelines for DiffServ Service Classes.
- RFC 8325 — Mapping Diffserv to IEEE 802.11.
- RFC 3168 — Addition of ECN to IP (interacts with the marking profile on
  lossless classes).

Vendor documentation (operational reference, not cited for any claim):

- NVIDIA Spectrum / ConnectX "RoCE QoS best practices" and "DCQCN
  configuration" guides for the ConnectX firmware in use.
- NVIDIA DOCA documentation. https://docs.nvidia.com/.
- Arista EOS, Cisco NX-OS, Broadcom SONiC QoS configuration guides for
  the target switch platform.

Cross-reference inside this module:

- `exercise-02` — DCQCN tuning cookbook (the ECN marking profile for the
  lossless classes is set there).
- `exercise-03` — AR enablement must be scoped per class; this map is
  the input.
- `exercise-05` — SRD/UET/Aquila comparative read (UET fabrics have a
  simpler QoS story because losslessness is not a hard requirement).

Work-packet governance sources (listed for completeness, not cited for any
QoS claim):

- OWASP Machine Learning Security Top 10 — https://owasp.org/www-project-machine-learning-security-top-10/
- MITRE ATLAS — https://atlas.mitre.org/
- NIST AI RMF — https://www.nist.gov/itl/ai-risk-management-framework
