# exercise-02: pKey / VRF Tenant Isolation Drill — Solution

## 1. Solution overview

Multi-tenant AI fabrics isolate tenants in the data plane with two
mechanisms that live on different stacks but solve the same problem:

- **InfiniBand Partition Keys (pKeys).** Defined by IBTA Architecture
  Specification Vol 1, pKeys partition a subnet so that only HCA ports
  which the Subnet Manager has added to a partition can initiate or
  accept a Queue Pair on it. A packet whose pKey does not match the
  destination's partition membership is dropped by the HCA.
- **Ethernet VRFs (optionally with EVPN).** A VRF is a per-tenant
  routing table on a switch/router; EVPN (RFC 7432, RFC 8365) extends
  this across a fabric with a type-2 (MAC/IP) and type-5 (prefix) route
  family. For RoCEv2 fabrics the per-tenant VRF is the usual isolation
  boundary because RoCEv2 rides UDP/IP and therefore inherits L3
  routing-domain isolation.

This exercise is a *drill*: the learner provisions a two-tenant
isolation setup, then runs a prescribed set of leak tests to confirm
that a misbehaving tenant cannot (a) send to the other tenant's
endpoints, (b) hear the other tenant's multicast / discovery traffic,
or (c) traverse the control plane by spoofing GUIDs or MACs.

Scope boundaries:

- The drill addresses *data-plane* tenant isolation and the Subnet
  Manager / control-plane configuration that enforces it. It does not
  cover orchestrator (K8s/Slurm) RBAC or image-level tenancy, which are
  covered in exercise-03 (DPU trust boundary) and the platform module.
- The pKey path is specific to InfiniBand. The VRF/EVPN path applies to
  Ethernet (including RoCEv2). The learner must implement both or
  state which stack their cluster runs; a cluster that runs both (IB
  compute + Ethernet storage) does both.

## 2. Implementation — worked drill

### 2.1 InfiniBand pKey half

OpenSM reads partition membership from `partitions.conf`. The
canonical two-tenant file:

```
# /etc/opensm/partitions.conf
# Partition name=<pkey hex>, options : member_list ;
# Default=0x7fff uses defmember=limited so tenant ports that OpenSM
# implicitly places in Default become *limited* members. Two limited
# members of the same partition cannot talk to each other, so a tenant
# cannot cross the isolation boundary by selecting pKey 0x7fff.
# Management utilities that need full-Default access are listed
# explicitly below with "full" to override the default.
Default=0x7fff , ipoib , defmember=limited :
    ALL,
    0x0002c90300ffff01=full,       # management/SM host GUID
    0x0002c90300ffff02=full ;      # second management host GUID

TenantA=0x0001 , ipoib , rate=7 , mtu=5 , defmember=full :
    0x0002c90300aabb01, 0x0002c90300aabb02,
    0x0002c90300aabb03, 0x0002c90300aabb04 ;

TenantB=0x0002 , ipoib , rate=7 , mtu=5 , defmember=full :
    0x0002c90300ccdd01, 0x0002c90300ccdd02,
    0x0002c90300ccdd03, 0x0002c90300ccdd04 ;
```

Notes drawn directly from the OpenSM manpage and `partitions.conf`
header:

- The high bit of a pKey table entry distinguishes **full**
  (`0x8000` set) from **limited** (`0x0000` set) membership; a limited
  member can talk to full members of the same partition but not to
  other limited members. In `partitions.conf` the 15-bit base pKey is
  written without the high bit (`0x0001`, `0x0002`) and OpenSM OR's in
  `0x8000` per member according to `defmember=` or an explicit
  `GUID=full|limited` suffix. `Default=0x7fff` uses
  `defmember=limited` so its implicit members land with the high bit
  clear and cannot inter-communicate on 0x7fff.
- Membership is listed by port **GUID** (not by LID; LIDs are
  SM-assigned and ephemeral and are the exact value a hostile tenant
  would be trying to spoof).
- `Default=0x7fff` *must* exist; many management utilities (`ibstat`,
  `perfquery` against SA, SRP enumeration) attach on it. Tenant QPs
  must **not** be full members of Default. Using `defmember=limited`
  on Default is the mechanism that prevents tenant-to-tenant traffic
  on 0x7fff even when every port is implicitly a Default member.
- `rate=7` (56 Gb/s) and `mtu=5` (4096 B) are the MADSMPMtu/Rate
  enumerations from IBTA Vol 1 §13.4.5; set them to the partition's
  SLA, not the default. Allowing a tenant partition to use the full
  link rate by default negates the SL/VL bandwidth split.

Apply with:

```bash
# Reload OpenSM so it re-reads the partition file.
systemctl reload opensm   # or: kill -HUP $(pidof opensm)

# Dump what the SM actually programmed into each port.
saquery -P                # list partitions as advertised by the SA
smpquery pkey <LID>       # read a given port's pKey table
sminfo                    # confirm which SM is master
```

Subnet Manager high-availability matters here: if a standby SM takes
over and reads a stale `partitions.conf`, every HCA port's pKey table
is re-programmed to the stale copy at the next sweep. The partition
file must be identical on every SM and under configuration management.

### 2.2 Ethernet VRF / EVPN half

For an Ethernet fabric (RoCEv2, storage, management), the two-tenant
setup is per-tenant VRF on each leaf with EVPN Type-5 route exchange.
Linux-kernel-based reference (FRR 8.x, VRF-lite plus EVPN):

```bash
# /etc/frr/frr.conf (excerpt, Leaf-01)
vrf TenantA
 vni 10001
exit-vrf
vrf TenantB
 vni 10002
exit-vrf

router bgp 65001
 bgp router-id 10.0.0.1
 neighbor FABRIC peer-group
 neighbor FABRIC remote-as external
 neighbor 10.0.255.1 peer-group FABRIC   # spine
 address-family l2vpn evpn
  neighbor FABRIC activate
  advertise-all-vni
 exit-address-family

router bgp 65001 vrf TenantA
 address-family ipv4 unicast
  redistribute connected
 exit-address-family
 address-family l2vpn evpn
  advertise ipv4 unicast
 exit-address-family

router bgp 65001 vrf TenantB
 address-family ipv4 unicast
  redistribute connected
 exit-address-family
 address-family l2vpn evpn
  advertise ipv4 unicast
 exit-address-family
```

Attach tenant SVIs to the correct VRF:

```bash
ip link add TenantA type vrf table 100
ip link set TenantA up
ip link add Vlan100 link bond0 type vlan id 100
ip link set Vlan100 master TenantA
ip addr add 10.100.0.1/24 dev Vlan100

ip link add TenantB type vrf table 200
ip link set TenantB up
ip link add Vlan200 link bond0 type vlan id 200
ip link set Vlan200 master TenantB
ip addr add 10.200.0.1/24 dev Vlan200
```

Verify with:

```bash
ip -d link show TenantA
ip -d link show TenantB
ip route show vrf TenantA
ip route show vrf TenantB
vtysh -c "show bgp l2vpn evpn"
vtysh -c "show bgp vrf TenantA ipv4 unicast"
```

The invariant that validates isolation: `ip route show vrf TenantA`
contains no prefix from TenantB's VNI, and vice versa. An EVPN
mis-import (a route target shared by accident) breaks tenant isolation
without any config warning.

### 2.3 The drill — four prescribed leak tests

The learner runs these four tests from each tenant's compute node
and documents the expected failure.

**Test 1 — Cross-partition connect (IB).**

`ibv_rc_pingpong`'s `-p` flag selects the TCP port used for its
out-of-band setup handshake; it does **not** select a pKey, and the
tool hard-codes `pkey_index = 0` when it builds the QP. Use a tool
that exposes the pKey-index on the verbs API instead — the perftest
suite (`ib_write_bw` / `ib_send_bw` / `ib_read_bw`) accepts `-k
<pkey_index>`, which is passed through to `ibv_modify_qp(... attr.
pkey_index ...)` on the RST→INIT transition.

First confirm what the SM actually programmed into TenantA's port:

```bash
# TenantA compute node. Lists every pKey table slot and its value.
for f in /sys/class/infiniband/mlx5_0/ports/1/pkeys/*; do
  echo "$(basename $f): $(cat $f)"
done
# Expected output for a correctly isolated TenantA port:
#   0: 0x7fff   (Default, limited per §2.1)
#   1: 0x8001   (TenantA, full)
#   2: 0x0000   (empty)
#   3: 0x0000   (empty)
#   ...
# No slot contains 0x0002 or 0x8002 — i.e., TenantB's pKey is absent.
```

Then attempt a connection against a TenantB target using a pkey-index
that either points to an empty slot or to Default:

```bash
# On a TenantA compute node, try to initialise a QP using pkey_index 2
# (which is empty — value 0x0000 — on a correctly configured port).
ib_write_bw -F <TenantB_node> -k 2
# Expected: "Couldn't modify QP to INIT" / EINVAL, because pkey_index 2
# refers to an invalid partition entry on this port.
#
# As a second variant, force pkey_index 0 (Default=0x7fff, limited).
ib_write_bw -F <TenantB_node> -k 0
# Expected: QP comes up but the RC connection to the TenantB responder
# never completes handshake, because TenantB's management-host GUIDs
# are the only *full* members of Default — two limited members cannot
# communicate on 0x7fff. Perftest reports a connect timeout.
```

Pass criterion: no variant of the test completes a wire-level data
transfer. The failure mode must be either (a) `ibv_modify_qp` to INIT
returning EINVAL on the empty pkey_index, or (b) the Default-partition
variant timing out at CM handshake because both sides are limited
members. A pass at wire level — perftest reporting throughput —
would mean either the SM programmed TenantB's pKey into TenantA's
port *or* Default is still `defmember=full`; both are isolation
breaks that §2.1 was written to prevent.

**Test 2 — Cross-VRF reachability (Ethernet / RoCEv2).**

```bash
# From a TenantA host, attempt L3 reach into TenantB's subnet.
ping -c 2 10.200.0.2
# Expected: "Network is unreachable" or ICMP admin-prohibited.

# Attempt RoCEv2 CM to a TenantB target directly on its IP.
rping -c -a 10.200.0.2 -v
# Expected: CM timeout, because the leaf has no route from TenantA's
# VRF to TenantB's VRF.
```

Pass criterion: no ICMP echo, no RDMA CM reply. If either succeeds, a
route is leaking between VRFs — usually a shared route target in the
EVPN config or a stray static route.

**Test 3 — Multicast / discovery leak (IB).**

```bash
# TenantA attempts to join the SA-advertised MC group for TenantB.
saquery -g                      # should NOT list TenantB-only MC GIDs
# If TenantB uses IP-over-IB, check that ff12 all-nodes MC isn't shared:
rdma link show                  # pkey per link listed
```

Pass criterion: SA queries from a port only in TenantA's pKey table
return no groups whose scope is TenantB-only. The IBTA SA filters
responses by partition membership, so a leak here means the SM
isn't enforcing or that both tenants are mistakenly in `Default`.

**Test 4 — GUID / MAC spoof (both stacks).**

```bash
# Change port GUID on TenantA node to a TenantB value (lab only).
# IB: GUID is burned into firmware; test is really whether an
# attacker who replaces a card gains partition membership.
ibstat                                # record original GUID
# After swapping to TenantB's GUID, re-sweep OpenSM.
saquery -N                            # confirm the new GUID shows
                                      # partitions per partitions.conf

# Ethernet: change MAC to a TenantB value and re-ARP.
ip link set bond0 address <TenantB_MAC>
```

Pass criterion:

- IB: the SM must not grant TenantB membership to a port the operator
  did not explicitly list. If a spoofed GUID *does* get added to
  TenantB's partition because the operator used a wildcard (`ALL`,
  `SELF`, or a GUID glob) in `partitions.conf`, that is a finding.
- Ethernet: a MAC change on one side must not succeed at traversing
  the fabric into TenantB's VRF — EVPN ties the MAC to a VNI and a
  route-target, so a port in VNI 10001 cannot source traffic into
  VNI 10002 regardless of MAC.

### 2.4 Audit script

A single auditing script to re-run before each tenant onboarding:

```bash
#!/usr/bin/env bash
set -euo pipefail

echo "== Subnet Manager =="
sminfo
echo
echo "== Programmed partitions (as advertised by SA) =="
saquery -P
echo
echo "== Port membership per host =="
for h in $(cat /etc/aicluster/hosts); do
  echo "--- $h ---"
  ssh "$h" "ibstat | grep -E 'Port |GUID'; \
            for p in /sys/class/infiniband/*/ports/*; do \
              echo pKey table $p; cat $p/pkeys/* 2>/dev/null | sort -u; \
            done"
done
echo
echo "== Default-partition drift =="
# Default=0x7fff must be defmember=limited; any 'defmember=full' on
# the Default line, or any tenant GUID promoted to '=full' inside the
# Default block, reopens cross-tenant traffic on 0x7fff.
awk '/^Default=/{inblk=1} inblk && /defmember=full/{print "WARN:", FILENAME":"FNR, $0} /;/{inblk=0}' \
    /etc/opensm/partitions.conf
# Alert on wildcard ALL/SELF/glob *outside* the Default block (Default
# legitimately uses ALL as implicit-limited membership). In tenant
# partitions these wildcards would silently include every new port.
awk '/^Default=/{inblk=1; next} /;/{inblk=0; next} !inblk && /ALL|SELF|\*/{print "WARN wildcard in tenant partition:", FILENAME":"FNR, $0}' \
    /etc/opensm/partitions.conf
echo
echo "== VRF import/export sanity =="
for v in TenantA TenantB; do
  vtysh -c "show bgp vrf $v l2vpn evpn import-rt"
  vtysh -c "show bgp vrf $v l2vpn evpn export-rt"
done
```

The `vtysh` check at the end is the one that most often finds the
real bug: a copy-paste of a route-target between tenant VRFs leaks
every prefix.

### 2.5 Backing out a mis-provisioning

If the drill reveals a leak:

- **pKey leak** (TenantA port is listed as `=full` in Default, or its
  pKey table contains TenantB's pKey): remove the offending entry
  from `partitions.conf`, reload the SM, and confirm the port's
  `/sys/.../pkeys/*` table no longer contains any pKey with the high
  bit set that it should not — in particular, slot 0 (Default) must
  read `0x7fff` (limited), not `0xffff`, on tenant ports. An
  `rdma_cm` connection table flush may be needed on the affected host.
- **VRF leak** (TenantA route in TenantB VRF): identify the import RT
  that leaked, remove it, clear BGP neighbour, and run a purge on the
  affected prefixes before unlocking tenant traffic. On FRR, a
  `clear bgp evpn * soft in` is often enough.

## 3. Validation steps

A submission is valid if the evaluator can see all of:

1. A working `partitions.conf` (IB cluster) or FRR/vendor EVPN+VRF
   config (Ethernet cluster), with two named tenants and no wildcard
   membership.
2. Evidence from the Subnet Manager or BGP EVPN that both tenants are
   advertised and that their partitions / RT-sets do not overlap.
3. Output of all four leak tests (§2.3) showing the expected *failure*
   mode, with the error message copied in.
4. The audit script from §2.4 (or an equivalent) runs clean and shows
   no wildcard memberships and no shared route targets.
5. A one-paragraph rollback procedure matching §2.5.

## 4. Rubric / review checklist

| # | Criterion | Weight |
| - | --- | --- |
| R1 | `partitions.conf` or VRF/EVPN config is complete, parsable, and places tenants in disjoint partitions / RTs. | 20% |
| R2 | High-bit (`0x8000`) full-vs-limited membership semantics applied correctly (IB), or route-target import/export is tenant-scoped (Ethernet). | 15% |
| R3 | All four leak tests executed and documented with the error output. | 25% |
| R4 | At least one SM / BGP-EVPN verification command is shown and its output analysed. | 10% |
| R5 | Audit script produced and demonstrated. | 10% |
| R6 | Rollback steps are concrete (named command, named config object), not generic. | 10% |
| R7 | Default-partition hygiene called out: Default=0x7fff exists with `defmember=limited`, management hosts are the only `=full` entries, and no tenant GUID is promoted to full in Default. | 10% |

Pass bar: ≥ 70% total *and* R1 and R3 both scored.

## 5. Common mistakes

- **Putting tenant QPs in `Default=0x7fff` as *full* members.** Default
  must exist and must include management utilities (SM, SA queries,
  `perfquery`, SRP enumeration). The correct hygiene is
  `defmember=limited` on Default with explicit `GUID=full` only for the
  management hosts; leaving `defmember=full` on Default — or promoting
  tenant GUIDs to `=full` in it — reintroduces an any-to-any fabric
  via 0x7fff regardless of how disjoint the tenant partitions are.
- **Using `ALL` or a wildcard in `partitions.conf`.** It makes
  onboarding faster and *silently* breaks isolation at the next node
  swap. The audit script in §2.4 exists to catch this.
- **Identifying members by LID.** LIDs are ephemeral; a port reboot
  can re-assign one. Always use port GUIDs.
- **Forgetting the SM-pair sync.** Two SMs running on different
  `partitions.conf` versions will fight on every sweep; the current
  config depends on which SM is master this minute.
- **Shared route target across tenant VRFs.** Copy-paste of the RT line
  during tenant provisioning imports every prefix. EVPN emits no
  warning for this.
- **Treating MAC/IP ACLs on the compute node as isolation.** A tenant
  with root can remove them. Isolation must be enforced on the SM /
  switch, not on the shared host, which is exactly what the DPU
  trust-boundary exercise (exercise-03) formalises.
- **Not testing multicast / discovery.** Point-to-point ping passes
  while the SA still leaks group lists. Test 3 is non-optional.
- **Testing isolation only on the current master SM.** Fail over and
  re-run. A standby with stale config is a real production outage.

## 6. References

- InfiniBand Trade Association, *IBTA Architecture Specification*,
  Vol 1, Release 1.5 or later, §3.5.9 "Partitioning" and §13.4.5
  (MAD rates/MTU enumerations):
  <https://www.infinibandta.org/ibta-specifications-download/>
- OpenSM project, `opensm(8)` manpage and the `partitions.conf`
  template distributed with the source:
  <https://github.com/linux-rdma/opensm/blob/master/opensm/opensm.8.in>
  and `opensm/doc/partition-config.txt` in the same repo.
- RFC 4364, *BGP/MPLS IP Virtual Private Networks (VPNs)* (VRF and
  route-target semantics): <https://www.rfc-editor.org/rfc/rfc4364>
- RFC 7432, *BGP MPLS-Based Ethernet VPN*:
  <https://www.rfc-editor.org/rfc/rfc7432>
- RFC 8365, *Network Virtualization Overlay Solution Using Ethernet
  VPN (EVPN)*: <https://www.rfc-editor.org/rfc/rfc8365>
- FRRouting documentation, *EVPN Configuration* and VRF tutorial:
  <https://docs.frrouting.org/en/latest/evpn.html>
- Linux kernel documentation, `Documentation/networking/vrf.rst`:
  <https://www.kernel.org/doc/html/latest/networking/vrf.html>
- NVIDIA, *MLNX_OFED User Manual* — `rdma` tool and `ibstat`/`smpquery`
  usage (vendor-side reference, not a facts source):
  <https://docs.nvidia.com/networking/>

<!-- Source-policy note: OWASP ML Top 10 and MITRE ATLAS do not
substantively govern pKey / VRF isolation configuration; the IBTA
specification and the IETF RFCs above are the authoritative sources.
OWASP ML02:2023 "Data Poisoning" is adjacent (an attacker crossing
tenant boundaries could poison another tenant's training data), and
that framing can be cited in the memo's threat-model section — but the
control itself is defined by IBTA and IETF, not OWASP. -->
