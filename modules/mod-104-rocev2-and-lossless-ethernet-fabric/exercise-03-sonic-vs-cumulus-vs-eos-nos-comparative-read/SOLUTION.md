# exercise-03: SONiC vs. Cumulus vs. EOS NOS Comparative Read — Solution

## 1. Solution overview

This is a comparative-design exercise. The learner picks a RoCE/AI
fabric scenario and, from the vendor documentation of the three main
production NOS options, produces a side-by-side read that lets a
platform team pick one with eyes open.

The three NOSes are not interchangeable commodities:

- **SONiC** — open-source (Linux Foundation / OCP), container-based
  stack originated at Microsoft. Runs on many Broadcom-/Nvidia-silicon
  switches via SAI. Strongest fit when you have in-house switch-ops
  engineering and want vendor-independence.
- **NVIDIA Cumulus Linux** — commercial Debian-based NOS, originally
  Cumulus Networks, now NVIDIA. Runs on NVIDIA Spectrum silicon;
  tightly integrated with NetQ telemetry and the Spectrum-X reference
  design.
- **Arista EOS** — commercial Linux-based NOS from Arista. Runs on
  Arista hardware (Broadcom and Jericho/Tomahawk silicon); strongest
  on operational maturity, CloudVision, and the Arista-AI reference
  designs.

The grader is looking for an **honest** comparison — the learner is
not expected to declare a single winner, but *is* expected to show
they can map requirements to a NOS without hand-waving.

## 2. Worked answer / Implementation

Below is a reference comparison matrix against the dimensions that
usually decide an AI-fabric NOS choice, followed by a worked
recommendation for a representative scenario.

### 2.1 Comparison matrix

| Dimension | SONiC | Cumulus Linux (NVIDIA) | Arista EOS |
|---|---|---|---|
| **Licensing / source** | Open source (Linux Foundation / OCP). Free. | Commercial, per-switch subscription. | Commercial, per-switch subscription. |
| **Support model** | Community + optional commercial support from integrators (Celestica, Edgecore, Aviz, NVIDIA for its SKUs, etc.). | Single-vendor support from NVIDIA. | Single-vendor support from Arista. |
| **Hardware support** | Broadest: any switch whose silicon has a SAI driver (Broadcom Tomahawk/Trident/Jericho, NVIDIA Spectrum, Marvell Teralynx, Innovium/Marvell). | NVIDIA Spectrum-series only. | Arista hardware only (Broadcom + Jericho). |
| **Config model** | `redis` ConfigDB + YANG, `config_db.json`, `sonic-cli` and newer `klish`-based CLI; GNMI/GNOI for programmability. | `nv` CLI (NVUE), YAML/JSON API, Ansible/Netlink underneath. | Industry-canonical "Arista CLI" (Cisco-like), eAPI JSON-RPC, gNMI, OpenConfig. |
| **RoCE / PFC / ECN** | Full feature set: PFC, WRED/ECN, PFC watchdog, dynamic buffer management, lossless pool. | Full feature set plus NVIDIA-specific telemetry (What-Just-Happened on Spectrum). | Full feature set with EOS-native telemetry (LANZ for microburst, DANZ for mirroring). |
| **EVPN-VXLAN** | Supported; feature parity varies per silicon and release. | Supported; strong Spectrum integration. | Mature, broadly deployed; MLAG/EVPN-MH. |
| **Adaptive routing / packet-level load balancing** | Depends on silicon: Broadcom DLB and NVIDIA adaptive routing both exposed via SAI; feature flags per release. | **Native integration with NVIDIA Spectrum-X adaptive routing and congestion control** — the Spectrum-X reference design is built on Cumulus (or SONiC) + Spectrum silicon + BlueField-3. | Arista's own "cluster-AI" / RDMA optimisations — e.g., cluster-wide load balancing, DLB on Jericho/Broadcom; exact feature names vary per platform (verify against Arista's current product page for the AI-fabric load-balancing feature before quoting a marketing name). |
| **Telemetry** | sFlow, streaming telemetry via gNMI, SAI counters, PFC counters; third-party collectors (Prometheus, Kafka). | NetQ (NVIDIA's commercial platform); switch-side telemetry hooks for Mellanox counters. | CloudVision + Telemetry Studio; LANZ for microburst detection. |
| **Automation** | Native Ansible, container-friendly, well-suited to a GitOps model. | NVUE declarative + Ansible; Nvidia Air emulation. | Arista's CloudVision Studios + Ansible / python-via-eAPI; cEOS-lab for CI. |
| **Operational maturity in AI fabrics** | Powers Microsoft Azure and a growing hyperscaler footprint (confirm current scale numbers from the live SONiC Foundation materials before quoting a port count). | Reference NOS for the NVIDIA Spectrum-X platform. | Deployed by Meta and others as part of Arista-AI reference designs (name specific customer references only from Arista's current public case-study pages). |
| **Pain points to disclose** | Release quality varies by silicon driver; operational tooling often needs in-house build-out. | Vendor-locked to NVIDIA hardware. | Vendor-locked to Arista hardware; proprietary. |

### 2.2 Worked recommendation (reference scenario)

**Scenario.** A 4 096-GPU training cluster, mostly a single-tenant
training workload, team has 3 FTE of switch-ops capacity, must ship in
≤9 months, and the hardware RFP has already standardised on NVIDIA
Spectrum-4 ToRs and BlueField-3 DPUs for Spectrum-X.

- **Primary pick: NVIDIA Cumulus Linux on Spectrum-4.**
  - Spectrum-X adaptive routing and congestion control are exposed
    natively; no need to chase feature-flag parity through a SAI
    driver.
  - Single-throat support from NVIDIA across silicon + NOS + DPU +
    GPU.
  - Fits the 9-month timeline because the Spectrum-X reference design
    is a turnkey starting point.
- **Credible alternative: SONiC on the same Spectrum-4 silicon** if
  the team has or can hire SONiC operational depth and wants to keep
  the NOS portable across future non-NVIDIA silicon. Expect more
  integration work and release-tracking responsibility.
- **Not Arista EOS in this scenario**, not because EOS is weak but
  because the hardware RFP already picked Spectrum-4, and EOS does not
  run on Spectrum-4.

**Scenario variant.** If the hardware RFP were open: Arista EOS on
Broadcom Jericho/Tomahawk would be a serious contender, trading
Spectrum-X-specific optimisations for Arista's operational maturity,
LANZ microburst telemetry, and multi-year production scale in large
AI training environments.

### 2.3 The decision filter (what actually matters)

Rank the following for the deployment; the top three usually pick the
NOS:

1. Which switch silicon is already decided? (Narrows the field
   immediately: Spectrum → Cumulus/SONiC; Arista hardware → EOS;
   Broadcom white-box → SONiC or vendor NOS.)
2. How much switch-ops engineering capacity exists in-house? (Low →
   commercial NOS; high → SONiC is viable.)
3. Is there a hard dependency on a vendor-specific AI feature
   (Spectrum-X CC, Arista AI-fabric load balancing)? (If yes, the
   paired NOS is heavily favoured.)
4. What telemetry platform is the organisation willing to run? (NetQ
   vs. CloudVision vs. open-source + gNMI collectors.)
5. What is the escape-hatch for a critical bug? (Who do you page at
   03:00? Community, NVIDIA TAC, or Arista TAC?)

## 3. Validation steps

Pick one candidate NOS from the matrix and perform the following
grounding checks before finalising:

1. Open the current *RoCE / Lossless Ethernet* page in that NOS's
   official documentation and confirm PFC, WRED/ECN, and PFC watchdog
   are all first-class features in the target release — not deferred
   to a roadmap note.
2. Open the current release notes and confirm the feature on your
   target silicon is not marked "beta" or "limited support".
3. Produce a rough configuration for a single leaf using the NOS's
   native config language (see exercise-02 for SONiC / Cumulus / EOS
   references). It should take less than a page.
4. Confirm there is a CI story for that NOS (SONiC in a container /
   `vs` virtual switch; NVIDIA Air for Cumulus; cEOS-lab for Arista).
   A NOS that cannot be put in a pipeline is a long-term liability.
5. Confirm the NOS exposes the counters needed for the exercise-02
   validation plan (PFC per priority, WRED/ECN hits, buffer
   occupancy).

## 4. Rubric / review checklist

- [ ] Matrix covers at least: licensing, hardware support, config
      model, RoCE feature set, EVPN support, telemetry, automation,
      maturity, pain points.
- [ ] Each cell makes a concrete claim, not "varies" or "it depends".
- [ ] A hardware-silicon constraint is identified as the first-order
      filter (it usually is).
- [ ] The "Spectrum-X requires Spectrum silicon" coupling is called
      out explicitly.
- [ ] The recommendation is tied to a scenario (team size, hardware,
      timeline), not presented as a universal winner.
- [ ] At least one credible alternative is kept alive; the answer is
      not "NOS X is best for everything".
- [ ] Any unverifiable specific claim (named customer, number of
      ports in production, etc.) is either sourced or flagged as
      a research gap for a later follow-up pass.
- [ ] A validation plan exists for how to ground-truth the matrix
      before buying.

## 5. Common mistakes

- Treating SONiC as a drop-in for the other two. Open source shifts
  work; it does not eliminate it.
- Confusing "NVIDIA Spectrum" (switch silicon) with "Spectrum-X" (the
  reference *platform* that combines Spectrum silicon, BlueField-3,
  and specific software features).
- Picking a NOS without checking silicon compatibility first.
- Leaning on marketing claims of "AI-optimised" without identifying
  which specific features (adaptive routing, dynamic load balancing,
  packet-level spraying, CC) are actually used by the planned
  workload.
- Ignoring day-two operations: telemetry, upgrade story, release
  cadence, support SLA. A switch is a 5–7 year asset.

## 6. References

- SONiC project home (OCP / Linux Foundation):
  https://sonicfoundation.dev/ and https://github.com/sonic-net
- SONiC architecture docs and SAI:
  https://github.com/sonic-net/SONiC/wiki
- NVIDIA Cumulus Linux documentation:
  https://docs.nvidia.com/networking-ethernet-software/cumulus-linux/
- NVIDIA Spectrum-X platform overview:
  https://www.nvidia.com/en-us/networking/spectrumx/
- Arista EOS documentation portal:
  https://www.arista.com/en/support/product-documentation
- OCP networking project pages (SAI, SONiC):
  https://www.opencompute.org/projects/networking
- Open Networking Foundation, OpenConfig and gNMI (the common
  automation substrate): https://openconfig.net/
