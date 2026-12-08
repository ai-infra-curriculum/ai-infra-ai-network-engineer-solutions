# mod-103 / exercise-06 — InfiniBand Diagnostics and Counter Triage

## 1. Solution overview

This exercise builds a **triage playbook**: given a reported symptom
("job wedged", "allreduce throughput halved last night", "link
flapping"), the on-call engineer walks the IB diagnostic stack from
easy-to-run to deep, interprets the right counters, and localizes
the problem to a port, cable, HCA, switch, or SM issue. The
deliverable is a one-page decision tree plus a scripted triage tool
that gathers the standard evidence bundle in order.

The toolchain is the stock `infiniband-diags` suite plus the stock
Performance Manager (`perfquery`, `ibqueryerrors`) and the SA
(`saquery`). All tools cited exist in the `infiniband-diags`
project; vendor-only tools (`mlxlink`, UFM) are optional add-ons and
are labeled as such.

## 2. Worked answer / Implementation

### 2.1 The one-page decision tree

```
Symptom reported
    │
    ├─ Hosts can't reach fabric at all?
    │     ├─ ibstat → Physical state = LinkUp?      no → cable / seating / mlxlink
    │     ├─ ibstat → State = Active?               no → SM down / partition issue
    │     └─ ibv_devinfo returns device?            no → driver / module load
    │
    ├─ Hosts reach fabric but a traffic flow fails?
    │     ├─ saquery PathRecord src→dst returns?    no → partition or routing gap
    │     ├─ ibdiagpath -l <src-lid>,<dst-lid>?     fails → path is broken / isolated
    │     └─ perftest fails but ping/saquery works?       → verbs / app layer
    │
    ├─ Bandwidth / latency regression (fabric "slow")?
    │     ├─ Width/rate negotiated down (iblinkinfo)?     yes → cable / port
    │     ├─ PortXmitWaitExt growing on busy ports?       yes → congestion / routing
    │     ├─ PortXmitDiscards growing on any switch?      yes → downstream credit loss
    │     └─ Compare perfquery pre/post idle vs. load.
    │
    └─ Fabric-wide errors / flapping?
          ├─ ibqueryerrors -s SymbolErrorCounter,…       → list dirty ports
          ├─ ibdiagnet                                     → full sweep + summary
          └─ LinkDownedCounter > 0 on specific ports?     → that port / cable
```

### 2.2 Tool-by-tool reference (concise)

Local HCA health:

- `ibstat` — per-port: State (`Active` wanted), Physical state
  (`LinkUp` wanted), Rate, LID, GUID. First thing to check.
- `ibstatus` — compact view of state + rate for each port.
- `ibv_devinfo -v [-d mlx5_0]` — HCA capabilities: active_mtu,
  active_width, active_speed, atomic_cap, max_qp, FW version.
- `ibhosts`, `ibswitches` — enumerate nodes and switches; sanity
  check that expected hosts are visible.

Fabric topology:

- `ibnetdiscover` — full subnet topology dump; diff two runs to
  find topology changes.
- `iblinkinfo` — per-link width/speed with both endpoints; the
  canonical tool for "which link is down-negotiated".
- `ibdiagnet` — runs the whole diagnostic battery: discovery,
  SM validation, counter sweep, SL-to-VL coherence. Produces a
  report under `/var/log/ibdiagnet2.*`.

Performance counters:

- `perfquery` — read `PortCounters` or `PortCountersExtended` on
  a single port. Use `-x` for 64-bit extended counters on NDR.
- `perfquery -a` — sweep all ports.
- `perfquery -R` — reset counters on a port.
- `ibqueryerrors -s <counter[,counter…]>` — scan the whole subnet
  for ports with non-zero error counters; compact triage summary.

Path / SM:

- `saquery` — query SA records: `PathRecord`, `NodeInfo`,
  `LinkRecord`, `PortInfoRecord`, `MCMemberRecord`.
- `sminfo` — which SM is master, what priority, state.
- `smpquery PKeyTable lid <LID> index 0` — check a port's PKey
  table matches the partition config.
- `smpquery SL2VL lid <LID>` — check SL-to-VL mapping programmed
  on a port.
- `ibdiagpath -l <src-lid>,<dst-lid>` or
  `ibdiagpath --src_name hostA --dest_name hostB` — walk the
  path, counter diff per hop, highlight the dirty hop.

Vendor (label as such in the playbook):

- `mlxlink -d mlx5_0 -p 1 -m` (NVIDIA) — PHY-layer telemetry
  (effective BER, signal integrity, FEC counters).
- `mlxconfig`, `mlxfwmanager`, `mlxcables` — HCA / cable
  interrogation for suspected hardware issues.

### 2.3 Counter interpretation table

The table is the heart of the exercise — knowing what each counter
*means* is what separates a competent on-call from a copy-paster.

| Counter | Family | What it means | Who's at fault, usually |
|---------|--------|---------------|-------------------------|
| `SymbolErrorCounter` | signal integrity | Byte-level receive error on a lane — bad cable, bad transceiver, dirty connector | Physical layer: cable / transceiver / port |
| `LinkErrorRecoveryCounter` | signal integrity | Link had to recover (retrain) | Marginal link, flaky hardware |
| `LinkDownedCounter` | signal integrity | Link went down and had to re-train; a non-zero and *growing* value is the smoking gun | Physical layer |
| `PortRcvErrors` | receive-side | Receive errors that aren't symbol errors (CRC etc.) | Physical + protocol boundary |
| `PortRcvRemotePhysicalErrors` | receive-side | Remote end told us it saw errors | Peer port / cable |
| `PortRcvSwitchRelayErrors` | receive-side | Switch dropped a packet because routing table said no next hop or bad DLID | Routing / SM state mismatch |
| `PortXmitDiscards` | congestion / back-pressure | Switch dropped packets destined to this egress because queue was full and credit expired | Downstream congestion, misconfigured QoS |
| `PortXmitConstraintErrors` | partition / pkey | Local port refused to transmit because pkey / QKey mismatch | Partition misconfig (positive signal in exercise 05 drill) |
| `PortRcvConstraintErrors` | partition / pkey | Receiving port saw a packet with a pkey/QKey it doesn't accept | Partition misconfig |
| `LocalLinkIntegrityErrors` | signal integrity | Local link had integrity events — consistent with marginal link | Physical layer |
| `ExcessiveBufferOverrunErrors` | flow control | Receiver's buffer overran — usually a flow-control / credit bug | Protocol / firmware |
| `VL15Dropped` | management | Management MADs dropped on VL15; concerning because VL15 is non-flow-controlled | SM / management traffic storm |
| `PortXmitWait` (Ext) | congestion | Cycles the port had packets ready but no credits — the canonical "congested" counter | Downstream congestion, insufficient routing diversity |
| `PortRcvData` / `PortXmitData` (Ext) | traffic | Bytes transferred; use 64-bit `*Ext` on NDR, 32-bit versions wrap in seconds | Not an error; baseline for % utilization |

Operating note: raw snapshots are almost useless. Always compare a
**rate of change** — take a snapshot, wait N seconds under load,
take another, subtract. The triage script below does this.

### 2.4 Triage evidence-bundle script

```bash
#!/usr/bin/env bash
# ib-triage.sh — gather the standard evidence bundle for an IB issue.
# Usage: ib-triage.sh <out-dir> [sample-seconds]
set -euo pipefail
OUT="${1:?output dir}"
WIN="${2:-30}"
mkdir -p "${OUT}"

run() { local name="$1"; shift; echo "+ $*" >&2; "$@" > "${OUT}/${name}.txt" 2>&1 || true; }

# 1. Local HCA state
run ibstat         ibstat
run ibstatus       ibstatus
run ibv_devinfo    ibv_devinfo -v

# 2. Topology (snapshot 1)
run ibnetdiscover.pre ibnetdiscover
run iblinkinfo.pre    iblinkinfo

# 3. SM state
run sminfo         sminfo
run saquery.lr     saquery LinkRecord
run saquery.nr     saquery NodeRecord

# 4. Counter snapshot 1 (extended)
run perfquery.pre    perfquery -x -a
run ibqueryerrors.pre ibqueryerrors -s \
   SymbolErrorCounter,LinkErrorRecoveryCounter,LinkDownedCounter,\
PortRcvErrors,PortRcvRemotePhysicalErrors,PortRcvSwitchRelayErrors,\
PortXmitDiscards,PortXmitConstraintErrors,PortRcvConstraintErrors,\
LocalLinkIntegrityErrors,ExcessiveBufferOverrunErrors,VL15Dropped

sleep "${WIN}"

# 5. Counter snapshot 2 (extended)
run perfquery.post    perfquery -x -a
run ibqueryerrors.post ibqueryerrors -s \
   SymbolErrorCounter,LinkErrorRecoveryCounter,LinkDownedCounter,\
PortRcvErrors,PortRcvRemotePhysicalErrors,PortRcvSwitchRelayErrors,\
PortXmitDiscards,PortXmitConstraintErrors,PortRcvConstraintErrors,\
LocalLinkIntegrityErrors,ExcessiveBufferOverrunErrors,VL15Dropped

# 6. Topology (snapshot 2 to diff for flapping)
run iblinkinfo.post   iblinkinfo

# 7. Full ibdiagnet (writes its own report dir)
run ibdiagnet.run     ibdiagnet --pc --get_cables --get_phy_info \
                                --output_dir "${OUT}/ibdiagnet"

# 8. Diff summaries (easy to read)
diff "${OUT}/perfquery.pre.txt" "${OUT}/perfquery.post.txt" \
  > "${OUT}/perfquery.diff.txt" || true
diff "${OUT}/iblinkinfo.pre.txt" "${OUT}/iblinkinfo.post.txt" \
  > "${OUT}/iblinkinfo.diff.txt" || true

echo "Evidence bundle in ${OUT}/"
```

`ibdiagnet` flag names have drifted across `infiniband-diags`
releases — `--pc`, `--get_cables`, and `--get_phy_info` are the
long-standing forms on the upstream OFA build but a given distro
package may rename, add, or drop subcommands (notably the
NVIDIA-shipped `ibdiagnet` in HPC-X carries additional options not
present in the upstream build). Operators must run
`ibdiagnet --help` on the installed release and substitute the
closest equivalent (e.g. `-P all`, `--get_cable_info`) where the
exact option name differs.

### 2.5 Worked triage example: "allreduce halved overnight"

1. **Run `ib-triage.sh`** under the workload.
2. **Scan `perfquery.diff.txt`** for `PortXmitWait*` jumping on a
   particular switch port between pre and post — that's the
   congestion point.
3. **If `PortXmitWait` dominates with no `PortRcvErrors`:** this is
   congestion, not damage. Confirm with `iblinkinfo` that no link
   has down-negotiated. Likely cause: traffic hot spot a routing
   engine isn't balancing (see exercise 07).
4. **If `SymbolErrorCounter` or `LinkDownedCounter` also jumps on
   the same port:** physical layer. `iblinkinfo` will usually
   show the width/rate degraded; hand off to the cable team.
5. **If `PortXmitDiscards` ↑ but `PortXmitWait` steady:** the
   switch is actively dropping — credit exhaustion downstream,
   usually a stuck/wedged destination port.
6. **If `ibdiagnet` SM-check section reports SL-to-VL incoherence:**
   the SM programmed inconsistent SL2VL on two switches — rerun
   `smpquery SL2VL` on the offenders.

## 3. Validation steps

Reviewer validates:

1. **Decision tree matches the counter table.** Any symptom branch
   that doesn't terminate on a counter check is a gap.
2. **Script is idempotent and self-contained.** `ib-triage.sh`
   runs on a healthy fabric and produces a complete bundle with
   near-empty diffs.
3. **Known-bad test.** With a physically bad cable or a
   deliberately mis-seated transceiver (a safe lab thing), the
   script's diffs flag the right port.
4. **Counter table completeness.** Every counter named in the
   table has (a) its family, (b) its meaning, (c) its usual
   fault class.
5. **Pre/post timing is respectful.** Running the triage bundle
   during a live training job does not materially perturb it
   (ibdiagnet is a sweep of MADs — low-rate but not zero).

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|-----------|--------|----------|
| Decision tree lands on a counter / tool on every branch | 15 % | No dead branches |
| Tool reference covers local, topology, counters, SM, path | 15 % | All five groups present |
| Counter interpretation table: family + meaning + fault class | 20 % | ≥12 counters |
| Triage script runs cleanly on healthy fabric | 15 % | Verified |
| Pre/post diff workflow (not raw snapshot) | 10 % | Script uses `sleep + diff` |
| Worked example tied to a real symptom | 15 % | Non-trivial reasoning |
| Vendor tools labeled as such | 5 % | `mlxlink` et al. flagged |
| `PortXmitWait` interpreted correctly as credit stall | 5 % | Not confused with errors |

Rejection triggers:

- Calling `PortXmitWait` an "error"; it is a load / congestion
  signal, not an error.
- Using 32-bit `PortRcvData`/`PortXmitData` on NDR links without
  the extended variant (counters wrap in seconds).
- Resetting counters (`perfquery -R`) inside the triage script
  before a snapshot (destroys evidence).
- Running `ibdiagnet` as the *first* step during a live incident
  without reading `ibstat` and `iblinkinfo` first (ibdiagnet is a
  bigger hammer; reach for it after quick checks).

## 5. Common mistakes

- **Reading raw counter values.** 32-bit counters wrap in seconds
  on NDR; you need deltas, not absolutes, and you need extended
  (64-bit) counters for data-volume counters.
- **Confusing `PortXmitWait` with error counters.** It grows when
  the port is credit-starved; it is the primary fabric congestion
  signal and must not be called an "error".
- **Using `perfquery -R` to "clear noise".** Resetting counters
  before taking a snapshot destroys the historical evidence that
  was going to answer the question.
- **Running `ibdiagnet` on a saturated fabric.** It's low-rate
  but it does generate MAD traffic; schedule.
- **Ignoring `VL15Dropped`.** Growth here is almost always a
  management-traffic issue (over-eager polling, SM storm) and is
  often the root cause of weird symptoms elsewhere.
- **Assuming "LinkUp" means "healthy".** A link that re-trained
  recently can show `LinkDownedCounter > 0` while currently being
  up; look at deltas.
- **Treating `SymbolErrorCounter` as "a few is fine".** Any growth
  under load deserves a cable inspection; a low non-zero *static*
  value is tolerable, growth is not.
- **Not snapshotting before the incident.** A good runbook has a
  nightly `ib-triage.sh` cron that archives a baseline bundle —
  the 3 a.m. "what changed" question is trivial with one.

## 6. References

Authoritative for this exercise:

- IBTA Volume 1, Performance Manager chapter — authoritative
  counter definitions.
- `infiniband-diags` project: man pages for `ibstat(1)`,
  `ibstatus(1)`, `ibv_devinfo(1)`, `ibnetdiscover(8)`,
  `iblinkinfo(8)`, `ibdiagnet(1)`, `ibdiagpath(1)`,
  `perfquery(8)`, `ibqueryerrors(8)`, `saquery(8)`,
  `sminfo(8)`, `smpquery(8)` —
  https://github.com/linux-rdma/infiniband-diags.
- OpenSM source — for cross-checking SM-side counter semantics
  and SM state.
- Kernel RDMA core verbs / counters docs —
  https://docs.kernel.org/infiniband/.

Vendor documentation (labeled):

- NVIDIA MFT (Mellanox Firmware Tools) — `mlxlink`, `mlxconfig`,
  `mlxcables`, `mlxfwmanager`. Required only for PHY-layer
  debugging beyond what `infiniband-diags` exposes.
- NVIDIA UFM for the equivalent dashboarded workflow.

Work-packet-listed security sources (OWASP ML Top 10, MITRE
ATLAS, NIST AI RMF) do not apply here and are not cited.
