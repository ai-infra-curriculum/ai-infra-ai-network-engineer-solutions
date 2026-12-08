# exercise-06: EVPN-VXLAN Multi-Tenant AI Pod — Solution

## 1. Solution overview

This is a design exercise. The learner must take the single-tenant RoCE
pod from exercise-04 and turn it into a **multi-tenant AI pod** using
EVPN-VXLAN as the overlay, while preserving the lossless RoCE
properties the back-end training fabric needs.

The grader is checking three things:

1. **Correct use of EVPN-VXLAN primitives** (VNI per tenant, VTEPs at
   the leaves, BGP EVPN control plane, anycast gateway, ESI-LAG /
   MH-ESI for dual-homing).
2. **End-to-end preservation of the lossless RoCE behaviour across
   the overlay** — MTU, DSCP, ECN, PFC must survive VXLAN
   encapsulation, or the design does not work.
3. **A principled isolation model** — the point of multi-tenant is
   that one tenant's bad behaviour is not allowed to degrade another
   tenant's RoCE.

RoCEv2 **can** run inside VXLAN, but a naive EVPN-VXLAN deployment
will break it — chiefly because VXLAN adds 50 B of outer headers and
because many enterprise EVPN designs re-mark DSCP on tunnel ingress.
This solution shows how to avoid those traps.

## 2. Worked answer / Implementation

### 2.1 Scenario

- 4 tenants, each with up to 256 GPUs on a shared 1 024-GPU Spectrum-X
  pod (from exercise-04).
- Tenants are isolated at L2 (each has its own broadcast domain and IP
  space, possibly overlapping).
- Each tenant runs RoCEv2 training jobs inside its tenancy; no
  tenant-to-tenant traffic is allowed by default.
- Fabric: Spectrum-X 2-tier Clos (32 leaves, 16 spines), BlueField-3
  DPUs.

### 2.2 Overlay design

| Component | Choice | Notes |
|---|---|---|
| Underlay routing | eBGP unnumbered between leaves and spines | Fast convergence, no IGP burden; standard SONiC / Cumulus / EOS pattern. |
| Overlay control plane | BGP EVPN (AFI 25, SAFI 70) | Each leaf is an EVPN speaker; spines are route reflectors. |
| Data plane | VXLAN | VNI per tenant L2 segment. |
| VTEPs | At the leaf (ToR) only | Spines are pure underlay routers. Keeps VXLAN out of the spine data plane. |
| Tenant mapping | 1 VRF per tenant for L3 overlay; 1 VNI per L2 segment inside the tenant | Tenant A → VRF 100 → L2 VNIs 10001, 10002…; Tenant B → VRF 200 → …; etc. |
| Gateways | Distributed anycast gateway (same IP / MAC on every leaf per tenant) | Allows GPU hosts to move racks without re-ARP. |
| Host attachment | Dual-homed via ESI-LAG (EVPN multi-homing, "all-active") | No MLAG; EVPN MH is the modern choice. |
| Route targets | One import/export RT per tenant VRF | Standard tenant isolation. |

### 2.3 Lossless-RoCE preservation inside VXLAN

The overlay must not break the exercise-02 RoCE lossless contract.
Four hard requirements:

1. **MTU math — the fabric MTU is 50 B (IPv4) / 70 B (IPv6) larger
   than the tenant MTU.**
   - Tenant MTU: 9 000 (jumbo).
   - Outer VXLAN headers: 14 (Eth) + 20 (IPv4) + 8 (UDP) + 8 (VXLAN)
     = 50 B (plus 4 B VLAN if present).
   - **Underlay MTU must be ≥ 9 050 B** (use 9 216 to be safe).
   - Any switch with underlay MTU < 9 050 silently drops large RoCE
     writes.
2. **DSCP preservation across VXLAN encap.** The outer IP header's
   DSCP must copy from the inner RoCE packet's DSCP, not be set to
   zero. On SONiC, Cumulus, and EOS this is a `tunnel qos
   copy-dscp` / `dscp-preserve` / `qos trust tunnel` style setting
   that is **off by default** in some releases.
3. **PFC on the physical leaves and spines applies to the outer
   priority.** Because switches place the frame in the lossless queue
   based on the outer DSCP, preserved DSCP is exactly how PFC
   coverage extends to the overlay.
4. **ECN bits: copy-on-encap, propagate-on-decap.** Follow RFC 6040
   (ECN with tunnels): on encapsulation, copy the inner ECN into the
   outer ECN; on decapsulation, combine the inner and outer ECN using
   the RFC 6040 rules. Otherwise CE marks applied to the outer header
   while in transit are lost at the egress VTEP and DCQCN never
   reacts.

### 2.4 Isolation model

- **Data-plane isolation**: VNI/VRF separation. Cross-VNI traffic
  must traverse an explicit route leak or an external firewall.
- **QoS isolation**: do **not** rely on separate priorities per
  tenant — the fabric only has one RoCE lossless priority, and giving
  tenants separate PFC classes consumes scarce buffer pools. Instead,
  cap per-tenant bandwidth at the VTEP using policer / shaper
  primitives, and rely on EVPN BUM suppression to stop one tenant's
  flooding from touching another.
- **Blast-radius isolation**: enable EVPN BUM rate limiting and ARP
  suppression. Enable storm-control on edge ports. Enable the PFC
  watchdog (as always); confirm that the watchdog's drop action is
  per-port-per-priority so a Tenant-A deadlock does not take down a
  Tenant-B flow sharing the same leaf.
- **Control-plane isolation**: keep each tenant's management access
  on the front-end fabric (separate physical plane), not on the RoCE
  back-end.

### 2.5 Reference config fragments (Cumulus / NVUE)

Underlay BGP (same as exercise-04). Overlay additions:

```bash
# Enable EVPN on the BGP session
nv set vrf default router bgp address-family l2vpn-evpn enable on
nv set vrf default router bgp address-family l2vpn-evpn advertise-all-vni on

# Create a tenant VRF + L3 VNI
nv set vrf TENANT_A router bgp autonomous-system 65001
nv set vrf TENANT_A router bgp router-id 10.0.1.1
nv set vrf TENANT_A evpn vni 99100
nv set vrf TENANT_A evpn route-target auto

# Create an L2 VNI / VLAN
nv set bridge domain br_default vlan 100 vni 10100
nv set bridge domain br_default vlan 100 ptp enable off

# Distributed anycast gateway for the L2 VNI
nv set interface vlan100 ip address 10.100.0.1/24
nv set interface vlan100 ip vrr address 10.100.0.1/24
nv set interface vlan100 ip vrr mac-address 44:38:39:ff:00:64

# ESI-LAG on a server port pair
nv set interface bond1 bond lacp-bypass off
nv set interface bond1 evpn multihoming segment identifier 00:11:22:33:44:55:66:77:00:01
nv set interface bond1 evpn multihoming segment local-id 1

# Carry DSCP + ECN across the VXLAN tunnel
nv set qos remark trust dscp
nv set qos remark trust tunnel-dscp on         # inner->outer DSCP copy
nv set nve vxlan source-address 10.0.1.1
nv set nve vxlan mac-learning off              # EVPN provides MAC learning
```

(The exact NVUE keywords for inner→outer DSCP preservation and RFC
6040 ECN mode have shifted across Cumulus Linux releases; confirm
against the current release's QoS reference before deploying this
snippet.)

Equivalent intent on SONiC lives in `VXLAN`, `EVPN_RT`, `VRF`, and
`TUNNEL` config-DB tables and the `QoS` tables from exercise-02; on
EOS the equivalent is the `interface Vxlan1`, `vrf instance`,
`router bgp … address-family evpn`, and `qos trust tunnel dscp`
command set.

### 2.6 Per-tenant verification plan

For each tenant:

1. From a GPU in Tenant A, `ib_write_bw` to another GPU in Tenant A,
   on a different leaf: ~line rate, zero loss.
2. From a GPU in Tenant A, `ib_write_bw` to a GPU in Tenant B
   (without an explicit route leak): **must fail** — connectivity is
   not expected.
3. On a leaf, capture a VXLAN-encap'd RoCE packet and confirm:
   - Outer UDP port = 4789 (VXLAN) with the inner UDP port = 4791
     (RoCE).
   - Outer DSCP = inner DSCP (the preservation rule).
   - Outer MTU-related fields consistent with 9 216 B underlay MTU.
4. Force an ECN mark on the outer header by setting a low WRED
   threshold, and confirm DCQCN reacts on the sender (CNP TX
   counter rises on the Tenant A sender). This proves the RFC 6040
   decap behaviour is correct.
5. Simulate a Tenant A PFC storm: watchdog triggers only on the
   Tenant A-serving port / priority; Tenant B RoCE throughput is
   unaffected.

## 3. Validation steps

(See 2.6 for per-tenant tests.) In addition:

1. **EVPN route table sanity.** On every leaf, `show bgp l2vpn evpn
   summary` shows BGP sessions up; `show bgp l2vpn evpn` shows Type-2
   (MAC/IP) routes for every attached host and Type-3 (IMET) routes
   for every VNI.
2. **MH-ESI sanity.** Pull one of a dual-homed pair's cables; failover
   is sub-second; EVPN Type-1 (A-D per ES) withdraws triggers quick
   mass withdrawal.
3. **MTU regression.** Deliberately misconfigure one spine to 1 500 B;
   confirm RoCE throughput collapses (demonstrating the MTU
   dependency), then restore.
4. **DSCP preservation regression.** Deliberately disable
   inner→outer DSCP copy on one leaf; confirm RoCE from a host
   behind that leaf now drops into the best-effort queue and suffers
   loss under incast.

## 4. Rubric / review checklist

- [ ] Underlay is BGP-unnumbered (or similar) with VTEPs only at the
      leaves.
- [ ] EVPN is explicitly used as the overlay control plane (not static
      VXLAN with flood-and-learn).
- [ ] Tenant isolation uses VRF per tenant plus VNI per L2 segment,
      with route targets articulated.
- [ ] Distributed anycast gateway (or VRR equivalent) is called out.
- [ ] Host dual-homing uses EVPN-MH / ESI-LAG, not legacy MLAG.
- [ ] The 50 B / 70 B overhead and the underlay MTU floor are
      explicit.
- [ ] Inner → outer DSCP copy is explicit.
- [ ] RFC 6040 ECN propagation is explicit.
- [ ] PFC watchdog scope (per-port-per-priority) is addressed for
      multi-tenant safety.
- [ ] Per-tenant bandwidth limiting is addressed at the VTEP, not by
      inventing new PFC classes.
- [ ] A validation plan is included and includes both positive and
      negative tests (A→A succeeds, A→B fails without a leak).

## 5. Common mistakes

- Forgetting the underlay MTU ≥ tenant MTU + overlay overhead.
- Leaving DSCP un-copied on encap, which silently drops RoCE out of
  the lossless queue inside the fabric.
- Relying on RFC 2983 "pipe mode" ECN semantics (which effectively
  ignore outer ECN marks); RoCE needs RFC 6040 "full-functionality"
  mode so marks propagate.
- Giving each tenant its own PFC class. PFC classes are a scarce
  resource and must be shared; use VNI isolation and per-tenant
  policing instead.
- Running VTEPs on spines. Keeps VXLAN encapsulation out of the
  spine data path; VTEPs belong on leaves.
- Using legacy MLAG for dual-homing when EVPN-MH is the standard-
  track answer.

## 6. References

- RFC 7432, *BGP MPLS-Based Ethernet VPN*:
  https://www.rfc-editor.org/rfc/rfc7432 (EVPN control plane).
- RFC 8365, *A Network Virtualization Overlay Solution Using Ethernet
  VPN (EVPN)*: https://www.rfc-editor.org/rfc/rfc8365 (EVPN-VXLAN
  profile).
- RFC 7348, *Virtual eXtensible Local Area Network (VXLAN)*:
  https://www.rfc-editor.org/rfc/rfc7348 (VXLAN encapsulation).
- RFC 6040, *Tunnelling of Explicit Congestion Notification*:
  https://www.rfc-editor.org/rfc/rfc6040 (ECN propagation across
  tunnels).
- RFC 8926, *Geneve Protocol*: https://www.rfc-editor.org/rfc/rfc8926
  (alternative encap; not used here but worth knowing).
- IBTA *Annex A17 (RoCEv2)*:
  https://www.infinibandta.org/ibta-specification/
- NVIDIA Cumulus Linux, *EVPN and VXLAN* documentation:
  https://docs.nvidia.com/networking-ethernet-software/cumulus-linux/
- SONiC, *EVPN VXLAN High-Level Design*:
  https://github.com/sonic-net/SONiC/tree/master/doc/vxlan
- Arista EOS, *VXLAN with EVPN* configuration guides:
  https://www.arista.com/en/support/product-documentation
