# mod-103 / exercise-03 — OpenSM vs UFM — Subnet Manager Operation Dossier

## 1. Solution overview

The deliverable is a **decision dossier** that lets an AI-infrastructure
team pick between open-source OpenSM and NVIDIA Unified Fabric Manager
(UFM) for running a production InfiniBand cluster, with full
justification. The dossier is intentionally structured so that a
platform lead who has never touched IB can read it once and make the
call.

Both tools answer the same IBTA question: *who discovers the fabric,
assigns LIDs, computes routes, programs forwarding tables, enforces
partitions, and reacts to topology changes?* They answer it very
differently — OpenSM is a single daemon with text config files, UFM
is a product with a UI, REST API, telemetry stack, and a supported
upgrade path.

Deliverable shape:

1. One-page executive summary with the recommended default and the
   conditions under which it flips.
2. Detailed comparison table across ten operational axes.
3. Worked configuration snippet for each (OpenSM `opensm.conf` +
   `partitions.conf`, and a UFM REST / CLI equivalent for the same
   partition definition).
4. Runbook pointers (SM election, failover, routing engine change,
   fabric sweep forcing).

## 2. Worked answer / Implementation

### 2.1 Executive summary

Pick **UFM** when the cluster is ≥ 128 nodes, is multi-tenant, needs
cable / port inventory dashboards, or has a 24×7 operations team with
NVIDIA support contracts. Pick **OpenSM** when the cluster is small
(≤ 64 nodes) and single-tenant, when the team is already comfortable
with text-file config and git-driven ops, or when the fabric is a lab
/ research environment where licensing cost outweighs features.

Hybrid is possible — UFM can embed or coordinate with OpenSM
internally for the actual SM function — but a cluster must pick one
*source of truth* for the SM state. Dual-operator mode (two
independent SMs competing) is a misconfiguration.

### 2.2 Ten-axis comparison

| Axis | OpenSM | UFM |
|------|--------|-----|
| License | GPL / BSD (open source, under `linux-rdma`) | Commercial (NVIDIA license) |
| Deploy shape | Single daemon per host; file-based config | Appliance / VM / HA pair; REST API + Web UI |
| Config surface | `/etc/opensm/opensm.conf`, `partitions.conf`, `qos-policy.conf`, `prefix-routes.conf`, `root-guid.conf` | Web UI, REST API, CLI; config persisted in UFM DB |
| Routing engines | `minhop`, `updn`, `ftree`, `lash`, `dnup`, `torus-2QoS`, `dor`, `nue` (availability depends on OpenSM version) | Same engines underneath; selection via UFM UI/API |
| SM election / HA | Priority-based master election among running SMs (`sm_priority` + GUID tiebreak); no built-in service orchestration | Active/standby HA pair with managed failover |
| Partition mgmt | `partitions.conf` reloaded with SIGHUP | Partition CRUD via REST / UI, versioned |
| Telemetry | Must build externally (collectd / prometheus-ibstat / `ibdiagnet`) | Built-in telemetry, counters, alerts, cable health |
| Fabric visualization | None built-in | Topology map, cable connectivity, per-port drilldown |
| RBAC / audit | OS-level only | UFM users, roles, audit log |
| Scale (practical) | Thousands of nodes have been reported; subject to tuning | Designed for large-scale (NVIDIA-stated) production clusters; supported subnet-size ceiling is tracked per release in the UFM release notes — operators must cite the ceiling from the UFM version they are installing rather than from any third-party document |

### 2.3 Worked configuration — same partition definition in both

Target state: three partitions.

- `default` (PKey 0x7FFF, everyone a full member, enables IPoIB, MTU
  4 KiB).
- `train` (PKey 0x0100, only training hosts are full members).
- `storage` (PKey 0x0200, storage servers full members, training
  hosts limited members — training can talk to storage, storage
  nodes cannot talk to each other over this pkey without being
  full on it).

OpenSM `/etc/opensm/partitions.conf`:

```text
# Default partition — all nodes full, IPoIB enabled, 4 KiB MTU
default=0x7fff, ipoib, rate=7, mtu=5, scope=2, defmember=full : ALL=full ;

# Training partition — only the GUIDs in training-nodes.group are full
train=0x0100, ipoib=false, rate=7, mtu=5, defmember=limited :
    0xaaaa000000000001=full,
    0xaaaa000000000002=full,
    0xaaaa000000000003=full ;

# Storage partition — storage hosts full, training hosts limited.
storage=0x0200, ipoib=true, rate=7, mtu=5, defmember=limited :
    0xbbbb000000000001=full,
    0xbbbb000000000002=full,
    0xaaaa000000000001=limited,
    0xaaaa000000000002=limited,
    0xaaaa000000000003=limited ;
```

Notes a reviewer should see justified:

- `rate` and `mtu` are IBTA enumerations exposed by OpenSM
  (`rate=7` = 300 Gb/s class, `mtu=5` = 4096 B in the table that
  has been stable across the OpenSM 3.3 series). Because OpenSM's
  `partitions.conf(5)` man page is the authoritative mapping and
  new rate codes have been added for HDR / NDR / XDR as those
  speeds were ratified, operators must re-check the enumeration
  table against `man partitions.conf` on the OpenSM build they are
  shipping before choosing a non-default `rate=` value.
- MSB of PKey set ⇒ full member; unset ⇒ limited. Partitions.conf
  syntax uses `=full` / `=limited` to express this.
- `scope=2` on the default partition keeps multicast scope to the
  subnet; omit only with a documented reason.
- `ipoib=true` instructs the SM to create the IPoIB MCMemberRecord
  for the partition; omit if IPoIB is not used.

OpenSM `/etc/opensm/opensm.conf` relevant knobs:

```text
# SM priority: higher wins. Primary SM gets priority 15, standby 10.
sm_priority 15
# Routing engine (see exercise 07 for comparison)
routing_engine ftree
# Reload partitions.conf on SIGHUP without full sweep
reassign_lids FALSE
# Enable adaptive-routing hooks if the fabric supports it (vendor-dep.)
# enable_adaptive_routing TRUE
# Honor root GUIDs for ftree up/down determination
root_guid_file /etc/opensm/root-guid.conf
```

Starting / reloading:

```bash
sudo systemctl enable --now opensm
# After editing partitions.conf, reload without a full sweep:
sudo pkill -HUP opensmd      # or: systemctl kill -s HUP opensm
# Full resweep (expensive — triggers LID reassignment on heavy change)
sudo systemctl restart opensm
```

UFM equivalent (REST — authentication and exact paths vary across UFM
major versions; confirm against the UFM REST reference for the
installed version):

```bash
# Create the training partition
curl -k -u admin:<password> -X POST \
  https://${UFM_HOST}/ufmRest/resources/partitions \
  -H 'Content-Type: application/json' \
  -d '{
        "pkey": "0x0100",
        "ipoib": false,
        "mtu_limit": 5,
        "rate_limit": 7,
        "service_level": 0,
        "members": [
          {"guid": "0xaaaa000000000001", "membership": "full"},
          {"guid": "0xaaaa000000000002", "membership": "full"},
          {"guid": "0xaaaa000000000003", "membership": "full"}
        ]
      }'
```

The UFM REST surface is versioned: the `/ufmRest/resources/partitions`
path and its JSON schema have changed between UFM 6.x and later
major releases, so the exact URL, field names, and authentication
mechanism must be confirmed against the UFM REST reference bundled
with the operator's installed build before the snippet above is
pasted into a production runbook. The illustrative shape (pkey,
ipoib, mtu / rate limits, service level, per-GUID membership) has
been stable even where the exact field names have renamed.

### 2.4 SM election, failover, and routing-engine change runbook

OpenSM:

- Run two SMs — one on the fabric management host (priority 15), one
  on a redundant host (priority 10). Master election is priority-
  then-GUID-tiebreak; the current master is visible via `sminfo`.
- Planned failover: `systemctl stop opensm` on the master; the
  standby becomes master within one sweep cycle. `sminfo` on any
  node confirms the new master.
- Routing-engine change: edit `opensm.conf` → `systemctl restart
  opensm`. Changing routing engine is a disruptive operation on a
  running fabric; schedule a window. Do not attempt by SIGHUP.

UFM:

- HA pair configured at install time; failover is managed by UFM.
- SM state is visible in UFM UI and `ufm_ha_cluster_status` CLI.
- Routing-engine change is a UI/API action; UFM orchestrates the
  underlying SM restart.

Common to both:

- Validate the post-change fabric with `ibdiagnet` (counters clean,
  routing table coherent, no isolated nodes).
- Capture `ibnetdiscover` before and after for a diff.

## 3. Validation steps

A reviewer validates the dossier by:

1. **Dry-reading the comparison table.** Each axis must have a
   non-trivial, non-marketing answer for both tools.
2. **Running the OpenSM config.** Standing up OpenSM with the given
   `opensm.conf` + `partitions.conf` in a lab or `ibsim` subnet and
   confirming `smpartquery` returns the three partitions and the
   expected membership flags.
3. **Negative test on limited/limited.** From a training host
   (`limited` in `storage`), confirm RDMA to another training host
   over PKey `0x0200` fails. From the same host to a storage host
   (which is `full`) it succeeds. This proves the limited-member
   semantics were understood.
4. **SM failover.** Stop the master SM, confirm within one sweep the
   standby takes over (`sminfo`), confirm no fabric-wide LID
   reassignment (check `iblinkinfo`).
5. **UFM REST round-trip.** Issue the partition POST, then GET it
   back, confirm the body matches.
6. **Runbook completeness.** Reviewer follows the runbook on a lab
   fabric with no outside help; any step that requires a side quest
   is a gap.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|-----------|--------|----------|
| Exec summary names the primary trade-off | 10 % | Not "UFM is better" — gives the switching condition |
| Comparison table: all 10 axes non-trivial for both tools | 20 % | No marketing-only cells |
| OpenSM partitions.conf compiles and `smpartquery` matches | 20 % | Verified in lab |
| UFM equivalent snippet with version caveat | 10 % | Explicit REST path + version note |
| Failover runbook actually works | 15 % | Verified in lab |
| Routing-engine change is called out as disruptive | 10 % | Not treated as hot reload |
| Negative test for limited↔limited isolation | 15 % | Shown or scripted |

Rejection triggers:

- Treating `pkill -HUP opensmd` as a way to change routing engine
  (it is not — SIGHUP reloads partitions and qos-policy only).
- Setting `scope` or `rate` or `mtu` to values that don't match the
  IBTA enumeration.
- A partitions.conf that silently makes the default partition
  limited (every node drops off IPoIB and the fabric looks "down").

## 5. Common mistakes

- **Two active SMs.** Priority-tied SMs with the same GUID-sort
  tiebreak can flap; use distinct priorities and confirm.
- **Forgetting `defmember=limited`.** Without it, a partition line
  with `ipoib` and no explicit `=full`/`=limited` on each GUID gives
  everyone full membership — isolation collapses silently.
- **Reloading partitions with a service restart.** Causes an
  unnecessary full fabric sweep. Prefer SIGHUP for partition /
  qos-policy edits.
- **Using `ipoib=true` on a partition with limited→limited hosts.**
  The multicast group is created but limited↔limited can't
  communicate anyway, so the group isn't useful and generates noise
  on VL15 for joins.
- **Treating UFM as "just a UI."** UFM owns the SM lifecycle; manual
  `systemctl start opensm` on a UFM-managed host will conflict.
- **Ignoring routing-engine implications of the chosen partitions.**
  `ftree` requires a root GUID file and up/down discipline; running
  `ftree` on an unstructured topology fails silently (routes degrade
  to minhop-like behavior; see exercise 07).

## 6. References

Authoritative for this exercise:

- OpenSM source + man pages — https://github.com/linux-rdma/opensm;
  man pages `opensm(8)`, `opensm.conf(5)`, `partitions.conf(5)`,
  `qos-policy.conf(5)`.
- IBTA Volume 1, Subnet Management + Partitioning chapters.
- `infiniband-diags`: `sminfo`, `smpartquery`, `ibdiagnet`,
  `ibnetdiscover` (https://github.com/linux-rdma/infiniband-diags).

Vendor documentation (labeled):

- NVIDIA UFM Enterprise User Manual and REST API reference —
  https://docs.nvidia.com/networking/ (confirm the exact UFM version
  for REST path accuracy).
- NVIDIA UFM HA installation guide.

Work-packet-listed security sources (OWASP ML Top 10, MITRE ATLAS,
NIST AI RMF) are not relevant to subnet-manager operation and are
not cited.
