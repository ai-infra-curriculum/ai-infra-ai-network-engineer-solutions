# mod-103 / exercise-05 — pKey and Partition Isolation Drill

## 1. Solution overview

This is a hands-on drill. The learner must configure IB partitions
(pKeys) so that a mock multi-tenant fabric enforces isolation in the
way the IBTA spec promises, then **prove with negative tests** that
isolation actually holds. It is explicitly not enough to write the
config — the exercise is passed only when a traffic test from the
wrong partition *fails*, and a traffic test from the right partition
*succeeds*, both under the learner's control.

Scenario: four host roles sharing one physical subnet.

- Role A (`training-a`) — tenant A GPU hosts.
- Role B (`training-b`) — tenant B GPU hosts.
- Role S (`storage`) — shared storage servers accessible to both
  tenants, but tenant A and B must not talk to each other over IB.
- Role M (`management`) — operator hosts that need to talk to all.

Isolation goals:

- A ↔ A over IB: allowed.
- B ↔ B over IB: allowed.
- A ↔ B over IB: forbidden.
- A ↔ S and B ↔ S over IB: allowed (storage servers serve both).
- A ↔ A and B ↔ B over IPoIB: allowed (per-tenant IPoIB).
- Management ↔ anything on management pkey: allowed.

The drill explicitly exercises the **full vs. limited** membership
semantics — the storage partition relies on limited membership so
tenant hosts can reach storage but not each other on that pkey.

## 2. Worked answer / Implementation

### 2.1 Partition design

| Name | PKey | Default member | Explicit members |
|------|------|----------------|------------------|
| `default` | `0x7FFF` | limited | mgmt hosts = full; all others = limited |
| `tenant_a` | `0x0100` | limited | A hosts = full |
| `tenant_b` | `0x0200` | limited | B hosts = full |
| `storage` | `0x0300` | limited | storage hosts = full; A + B hosts = limited |
| `mgmt` | `0x0400` | limited | mgmt hosts = full |

Rationale for each choice (this *is* the grading material):

- The IBTA rule is that **limited members cannot communicate with
  each other on a given pkey**; they can only communicate with
  **full** members on that pkey. So putting tenant hosts as
  `limited` and storage as `full` on `storage` gives
  tenant↔storage ✔ but tenant↔tenant ✘ over that pkey — exactly
  the shared-storage pattern.
- Tenants get their own pkeys with themselves as `full`; neither
  tenant is listed on the other's pkey, so there is no path.
- The default partition (`0x7FFF`) is *not* left as "everyone
  full" — that would re-open the A↔B path over IPoIB. Make mgmt
  full and everyone else limited on default; this still lets
  management reach any host over default without exposing tenants
  to each other.

### 2.2 `partitions.conf` (ready to drop into `/etc/opensm/`)

```text
# Default partition: mgmt is full, everyone else limited.
# limited-vs-limited is blocked by the SM, so A/B hosts cannot
# use the default partition to reach each other.
default=0x7fff, ipoib, rate=7, mtu=5, scope=2, defmember=limited :
    0xMMMM000000000001=full,
    0xMMMM000000000002=full,
    ALL=limited ;

# Tenant A
tenant_a=0x0100, ipoib=true, rate=7, mtu=5, defmember=limited :
    0xAAAA000000000001=full,
    0xAAAA000000000002=full,
    0xAAAA000000000003=full ;

# Tenant B
tenant_b=0x0200, ipoib=true, rate=7, mtu=5, defmember=limited :
    0xBBBB000000000001=full,
    0xBBBB000000000002=full ;

# Storage partition: storage=full, tenants=limited, mgmt=full
# tenant_a <-> storage OK, tenant_b <-> storage OK,
# tenant_a <-> tenant_b on this pkey: blocked (limited<->limited)
storage=0x0300, ipoib=false, rate=7, mtu=5, defmember=limited :
    0xSSSS000000000001=full,
    0xSSSS000000000002=full,
    0xAAAA000000000001=limited,
    0xAAAA000000000002=limited,
    0xAAAA000000000003=limited,
    0xBBBB000000000001=limited,
    0xBBBB000000000002=limited,
    0xMMMM000000000001=full,
    0xMMMM000000000002=full ;

# Management
mgmt=0x0400, ipoib=false, rate=7, mtu=5, defmember=limited :
    0xMMMM000000000001=full,
    0xMMMM000000000002=full ;
```

GUIDs are placeholders (`0xAAAA…`, `0xBBBB…`, `0xSSSS…`,
`0xMMMM…`). Replace with real port GUIDs from `ibstat` /
`ibnetdiscover`.

Reload (preferred, no full sweep):

```bash
sudo systemctl kill -s HUP opensm
```

Confirm it took effect:

```bash
smpartquery                # enumerate partitions seen by SA
saquery -P                 # PathRecords including PKey
smpquery PKeyTable lid $LID index 0   # read a port's PKeyTable
```

### 2.3 IPoIB interface wiring per tenant

Each tenant partition that needs IP connectivity gets a dedicated
IPoIB child interface. Example on a tenant A host:

```bash
# Create ib0.0100 child inside tenant_a partition (0x0100)
sudo ip link add link ib0 name ib0.0100 type ipoib pkey 0x8100
sudo ip link set ib0.0100 up
sudo ip addr add 10.100.0.11/24 dev ib0.0100
```

Note the leading `0x8` — Linux expects the **full-membership form**
of the pkey (MSB set), so `0x0100` + full = `0x8100`. Using
`0x0100` on a host that is a full member produces a non-functional
interface.

The `ip link add … type ipoib pkey 0x8nnn` form and the
MSB-set convention have been stable in the IPoIB kernel driver
across the 5.x and 6.x Linux series and are documented in
`Documentation/infiniband/ipoib.rst` (also published at
https://docs.kernel.org/infiniband/ipoib.html). Operators on
backported kernels should still re-read the ipoib doc shipped
with the running kernel in case a distro has pulled in a driver
with different child-interface semantics.

### 2.4 Negative-test harness

```bash
#!/usr/bin/env bash
# isolation-drill.sh — run from tenant_a host with knowledge of
# the peer GUIDs/LIDs for tenant_b, storage, and another tenant_a.
set -euo pipefail

A_PEER=${A_PEER:?a-peer host or ip}
B_PEER=${B_PEER:?b-peer host or ip}
S_PEER=${S_PEER:?storage host or ip}
# perftest selects partitions via --pkey_index <N>, where N is the
# LOCAL HCA PKey-table slot for that partition — not the pkey value.
# Read the slot numbers off `smpquery PKeyTable <local-lid>` (or
# `cat /sys/class/infiniband/mlx5_0/ports/1/pkeys/*`) on this host
# and export them before running the drill. These are per-host and
# per-port; the values below are placeholders.
A_IDX=${A_IDX:?tenant_a pkey_index on local port (see smpquery PKeyTable)}
S_IDX=${S_IDX:?storage pkey_index on local port (see smpquery PKeyTable)}

# Positive: A <-> A over tenant_a. `cmd && echo OK` would mask a
# failed positive control — bash's `set -e` does not exit on a
# failing left-hand side of &&, so we gate explicitly and bail out
# so a no-op drill cannot silently print PASS below.
echo "[positive] A <-> A over tenant_a"
if ! ib_write_bw -d mlx5_0 -i 1 -s 1048576 -n 100 -x 0 \
      --pkey_index "${A_IDX}" "${A_PEER}"; then
  echo "FAIL: positive control A<->A over tenant_a did not complete"
  exit 1
fi
echo "A<->A OK"

# Positive: A <-> S over storage
echo "[positive] A <-> S over storage"
if ! ib_write_bw -d mlx5_0 -i 1 -s 1048576 -n 100 -x 0 \
      --pkey_index "${S_IDX}" "${S_PEER}"; then
  echo "FAIL: positive control A<->S over storage did not complete"
  exit 1
fi
echo "A<->S OK"

# Negative: A <-> B over tenant_a (B is not a member) — must fail
echo "[negative] A <-> B over tenant_a: must fail"
if ib_write_bw -d mlx5_0 -i 1 -s 1048576 -n 10 -x 0 \
     --pkey_index "${A_IDX}" "${B_PEER}"; then
  echo "FAIL: A reached B over tenant_a"
  exit 1
fi

# Negative: A <-> B over storage (both limited -> blocked) — must fail
echo "[negative] A <-> B over storage: must fail (limited<->limited)"
if ib_write_bw -d mlx5_0 -i 1 -s 1048576 -n 10 -x 0 \
     --pkey_index "${S_IDX}" "${B_PEER}"; then
  echo "FAIL: A reached B over storage"
  exit 1
fi

echo "ISOLATION DRILL PASS"
```

Upstream perftest selects a partition via `--pkey_index <N>`, whose
help text reads "PKey index to use for QP". The argument is the
local HCA's PKey-table slot for the partition, **not** the pkey
value itself — passing `0x8100` (the full-membership form of
`0x0100`) will either be rejected or be interpreted as an
out-of-range index. Look the slot up per host:

```bash
# Enumerate pkey-table slots and their values for port 1 of mlx5_0.
for f in /sys/class/infiniband/mlx5_0/ports/1/pkeys/*; do
  printf '%s -> %s\n' "${f##*/}" "$(cat "${f}")"
done
# or:
smpquery PKeyTable "$(ibstat mlx5_0 1 | awk '/Base lid/ {print $NF}')"
```

If the installed perftest build is too old to expose `--pkey_index`
at all (some older distro packages compile perftest without pkey
support), fall back to the alternate negative test below, which
exercises the same isolation guarantee through the SA rather than
through perftest.

If `perftest` on the installed build can't accept a pkey index
directly, the equivalent negative test is: query SA for a
PathRecord between A and B on pkey `0x0300`; isolation holds when
the SA returns no record.

```bash
saquery PathRecord -P 0x0300 --src-port <A-guid> --dgid <B-gid>
# Expect: no PathRecord (isolation intact)
```

## 3. Validation steps

1. **Partition table matches intent.** `smpartquery` lists 5
   partitions with the expected membership flags; `smpquery
   PKeyTable` on each port shows exactly the pkeys that port
   should hold.
2. **IPoIB child interfaces up.** `ip -details link show
   ib0.XXXX` returns `pkey 0xYYYY` (with MSB set) for each tenant.
3. **Positive flows pass.** `ib_write_bw` A↔A on `tenant_a` and
   A↔S on `storage` complete at expected rates.
4. **Negative flows fail.** A↔B attempts on *any* pkey time out
   or are refused with no PathRecord; `saquery` returns empty.
5. **Counter diff is clean.** No `PortXmitConstraintErrors` /
   `PortRcvConstraintErrors` ballooning on a legitimate flow;
   those constraint counters incrementing on the *negative*
   flows is the expected signal (the port enforced the pkey).
6. **SIGHUP reload works.** Removing a tenant's GUID from
   `partitions.conf`, SIGHUPing opensmd, and re-running negative
   tests shows that tenant losing access with no fabric sweep.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|-----------|--------|----------|
| Partition design rationale explains full vs. limited | 15 % | Named for each row |
| `partitions.conf` compiles and SM loads it | 15 % | `smpartquery` output in report |
| Default partition is NOT left as everyone-full | 10 % | Explicit in config |
| IPoIB child interfaces configured with MSB-set pkey | 10 % | Working `ip link` output |
| Positive and negative tests both present | 20 % | Both must be automated |
| Negative tests genuinely fail (not just slow) | 15 % | Evidence of enforcement |
| Constraint-error counters interpreted | 10 % | Called out in report |
| SIGHUP flow documented | 5 % | Reload without full sweep |

Rejection triggers:

- Default partition left as `ALL=full` — all isolation collapses
  over IPoIB.
- Using `0x0100` instead of `0x8100` on a full-member IPoIB child
  — interface silently non-functional.
- Declaring the drill passed with only positive tests.
- Two tenants listed as `full` on the same pkey.

## 5. Common mistakes

- **Forgetting the pkey MSB convention on IPoIB.** The Linux
  IPoIB driver expects the full-membership form (`0x8nnn`), not
  the bare pkey (`0x0nnn`). This bites every new user exactly
  once.
- **Leaving the default partition everyone-full.** The default
  partition is a trap: if it remains open, your beautiful tenant
  partitions don't isolate anything because every host already
  shares the default.
- **Confusing partition isolation with link encryption.** PKey
  isolation is enforcement by the switch / SM, not cryptographic.
  On-wire capture is still possible to an attacker with physical
  access. State this in the memo.
- **Treating `limited` as "read-only".** `limited` is a scoping
  flag for which peers you can talk to (only `full` members on
  that pkey); it is not a per-operation permission.
- **Overlapping tenants.** Putting a tenant host as `full` on
  two tenant partitions does not create cross-tenant
  communication by itself, but is usually a sign someone meant
  to add it to `storage` instead; audit for this.
- **Reloading with `systemctl restart`.** Causes an SM resweep
  and may trigger LID reassignment; prefer SIGHUP for
  partitions.conf and qos-policy.conf edits.
- **Not validating `PKeyTable`.** The SM might have accepted the
  config and still have failed to program a given port due to
  firmware / partition-table-size limits; confirm with
  `smpquery PKeyTable`.

## 6. References

Authoritative for this exercise:

- IBTA Volume 1, Partitioning chapter — pkey membership semantics
  (full vs. limited, default partition).
- `opensm`, `partitions.conf(5)` man page, OpenSM source tree —
  https://github.com/linux-rdma/opensm.
- `infiniband-diags`: `smpartquery`, `smpquery`, `saquery`,
  `ibdiagnet`.
- Linux `ipoib` kernel driver documentation (netdev / rdma docs)
  for child-interface + pkey semantics —
  https://docs.kernel.org/infiniband/ipoib.html.
- `perftest` — https://github.com/linux-rdma/perftest.

Vendor documentation (labeled):

- NVIDIA UFM partition-management guide (if the lab uses UFM
  instead of hand-written partitions.conf).
- NVIDIA DOCA-OFED IPoIB configuration guide.

Work-packet-listed security sources (OWASP ML Top 10, MITRE ATLAS,
NIST AI RMF) do not apply here and are not cited.
