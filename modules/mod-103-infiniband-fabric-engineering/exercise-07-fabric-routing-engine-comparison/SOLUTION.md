# mod-103 / exercise-07 — Fabric Routing Engine Comparison

## 1. Solution overview

OpenSM (and UFM's SM) programs the switch linear-forwarding tables
after every sweep by running a **routing engine** over the
discovered topology. The engine determines, for each
(switch, DLID) pair, the egress port a packet will take. The
routing engine is not the physical topology; it is the algorithm
that decides *how* to use that topology.

The exercise asks the learner to:

1. Enumerate the routing engines OpenSM ships with.
2. For each, name the topologies it's designed for and the
   **deadlock-freedom and load-balancing properties** it guarantees.
3. Pick the right engine for an AI-training fat-tree and write the
   OpenSM configuration (including root-GUID list and adaptive-
   routing toggles where applicable).
4. Run a comparative evaluation on a lab fabric: measure
   congestion-counter growth and allreduce throughput under
   `ftree` vs. `minhop` (or `updn`), with a documented workload.

The exercise explicitly distinguishes **routing engine**
(SM-controlled, deterministic routes) from **adaptive routing**
(switch-side, per-packet / per-flowlet decision between
alternative outputs offered by the engine). AR layers *on top of*
a routing engine; it does not replace it.

## 2. Worked answer / Implementation

### 2.1 OpenSM routing engines: at-a-glance table

| Engine | Target topology | Deadlock-free | Load balance | Notes |
|--------|------------------|----------------|--------------|------|
| `minhop` | Any | Not generally | Minimal — ties broken arbitrarily | Default fallback; fine for small/flat subnets |
| `updn` | Hierarchical / unstructured | Yes (up*/down* rule) | Weak | Uses a root to orient "up" and "down"; avoids cycles |
| `ftree` | Fat-tree (k-ary n-tree, Clos) | Yes (fat-tree is intrinsically DAG-oriented) | Strong — distributes destinations across up-links | **Standard for AI clusters** |
| `dnup` | Inverted up*/down* | Yes | Weak | Rare; variant of updn with inverted orientation |
| `lash` | Any | Yes via VL layering | Uses VLs to break cycles | Burns VLs; appropriate for irregular topologies |
| `dor` | Multi-dimensional mesh / torus | Dimension-ordered | Weak | Mostly historical for IB clusters |
| `torus-2QoS` | 2D / 3D torus | Yes (QoS VL layering) | Topology-aware | For torus topologies; uncommon in AI fat-tree world |
| `nue` | Various | Yes | Research engine (Nue routing) | Availability depends on OpenSM version |

The engines listed above are the long-standing set available in the
upstream OpenSM 3.3.x series; experimental or research engines
(`nue`, variants of `lash`) and vendor-patched engines (NVIDIA-only
additions shipped in HPC-X / UFM-bundled OpenSM) may be present or
absent depending on the installed build. The authoritative list for
any specific OpenSM binary is the `routing_engine` section of
`man opensm.conf` on that build; operators must re-check the table
against the installed man page before certifying this comparison
for a given fabric.

### 2.2 When to pick which

- **Fat-tree / Clos AI cluster (the overwhelming default).** Use
  `ftree`. The engine is explicitly designed for the k-ary n-tree
  topology, understands the up/down orientation from a declared
  root level, and spreads destinations across up-links to avoid
  per-link hot spots. Enable adaptive routing where supported for
  additional fine-grained balancing.
- **Dragonfly, hypercube, random-regular (research topologies).**
  Fat-tree assumptions don't hold; `ftree` will degrade silently.
  Use `lash` or the specific engine matching the topology family.
- **Small development subnet (≤ 16 nodes, single switch).** The
  choice barely matters; `minhop` is fine. Document that you
  made the choice deliberately.
- **Mixed hierarchical topology that isn't a strict fat-tree**
  (say, a leaf-and-spine with asymmetric spines). `updn` is
  deadlock-safe and gives predictable behavior; `ftree` without a
  valid root-GUID list falls back to non-fat-tree behavior.
- **Torus / multi-dimensional mesh.** Use `torus-2QoS` or `dor`.

### 2.3 OpenSM config for an AI fat-tree

`/etc/opensm/opensm.conf` fragment (only the routing-relevant
knobs):

```text
# Primary routing engine; comma-separated list for fallback order.
routing_engine ftree,minhop

# File listing the root GUIDs (top-of-tree switches). ftree uses
# this to orient up/down. Missing root-guid.conf => ftree falls
# back to minhop silently; make sure the file is present.
root_guid_file /etc/opensm/root-guid.conf

# File of per-node CN (compute node) GUIDs — optional but
# recommended for better up-port assignment.
cn_guid_file /etc/opensm/cn-guid.conf

# Optional: enable adaptive routing (vendor + switch-firmware
# dependent). For NVIDIA Quantum / Quantum-2 with AR support.
# ar_aggressive_mode TRUE
# use_ucast_cache TRUE

# Keep LIDs stable across sweeps for operational continuity
reassign_lids FALSE
```

`/etc/opensm/root-guid.conf`:

```text
# One GUID per line — the "spine" / top-of-tree switch GUIDs.
# Fill from `ibswitches` output after physical cabling is
# validated; usually all spine switches, not leaves.
0xaabb000000000011
0xaabb000000000012
0xaabb000000000013
0xaabb000000000014
```

The adaptive-routing and Nue-engine knobs commented out above are
vendor-patched extensions in NVIDIA / UFM-bundled OpenSM and are
not universally present in upstream OpenSM. Exact knob spellings
(`ar_aggressive_mode`, `use_ucast_cache`, `nue_max_num_vls`, etc.)
and their defaults have changed across OpenSM minor releases.
Before uncommenting any of these in a production `opensm.conf`,
confirm each knob exists in `man opensm.conf` on the installed
OpenSM build; a line OpenSM does not recognize is silently
ignored, which is the main failure mode here.

Apply + verify:

```bash
# Routing-engine change is disruptive; schedule a window.
sudo systemctl restart opensm
# After the first full sweep:
sudo ibdiagnet --routing --port_counters --output_dir /var/tmp/ibd-after
# Inspect the routing section — should state 'ftree' and list
# the root GUIDs it accepted.
```

### 2.4 Comparative evaluation harness

Design: hold the fabric and the workload constant; change only
the routing engine. Measure three quantities per engine:

1. **Aggregate allreduce bandwidth** (nccl-tests `all_reduce_perf`,
   large message, enough ranks that routing matters).
2. **`PortXmitWaitExt` growth** across the switches under load —
   the primary load-imbalance / congestion signal.
3. **`PortXmitDiscards`** — any growth here is credit-exhaustion;
   under the same workload, a better engine should show less.

```bash
#!/usr/bin/env bash
# routing-sweep.sh — compare routing engines under a fixed workload.
# Run on the SM host. Assumes the workload driver is runnable
# non-interactively (e.g. a Slurm job script invoked via `srun`).
set -euo pipefail
WORKLOAD=${WORKLOAD:?path to workload driver script}
OUT=${OUT:-./routing-sweep}
ENGINES=(ftree updn minhop)

mkdir -p "${OUT}"

# Build the list of switch LIDs once. perfquery with no destination
# queries only the local HCA — and this script runs on the SM host,
# which contributes nothing to the congestion we care about. Sweep
# every switch LID in the subnet and collect all ports per switch
# (that is what `-a` means: "all ports of the destination").
sweep_counters() {
  local out_file="$1"
  : > "${out_file}"
  while read -r lid; do
    [[ -n "${lid}" ]] || continue
    {
      echo "=== switch lid ${lid} ==="
      perfquery -x -a "${lid}" || true
    } >> "${out_file}"
  done < <(ibswitches | awk '/lid/ { for (i=1;i<=NF;i++) if ($i=="lid") print $(i+1) }')
}

for engine in "${ENGINES[@]}"; do
  echo "=== engine: ${engine} ==="
  sudo sed -i "s/^routing_engine .*/routing_engine ${engine},minhop/" \
    /etc/opensm/opensm.conf
  sudo systemctl restart opensm
  # Wait for the sweep to settle
  sleep 20
  sweep_counters "${OUT}/${engine}.perf.pre.txt"
  # Drive workload; capture allreduce numbers
  "${WORKLOAD}" > "${OUT}/${engine}.workload.log" 2>&1
  sweep_counters "${OUT}/${engine}.perf.post.txt"
  # Snapshot routing state
  sudo ibdiagnet --routing --output_dir "${OUT}/${engine}.ibd" || true
done
```

Report table shape (fill in from measurements):

| Engine | Allreduce BW (GB/s) | Σ ΔPortXmitWaitExt | Σ ΔPortXmitDiscards |
|--------|--------------------:|-------------------:|--------------------:|
| ftree  | *measured*          | *measured*         | *measured*          |
| updn   | *measured*          | *measured*         | *measured*          |
| minhop | *measured*          | *measured*         | *measured*          |

Expected pattern on an AI fat-tree: `ftree` wins both on allreduce
BW and on lower `PortXmitWait` growth; `minhop` shows noticeably
more congestion as participants scale. The learner must **present
their measurements**, not quote expected numbers.

### 2.5 Adaptive routing (AR) note

Adaptive routing is a switch-side feature that lets the switch
pick between a set of candidate egress ports provided by the
routing engine (typically up-links in a fat-tree). It layers on
top of `ftree`; AR without `ftree` on a fat-tree is often worse
than `ftree` alone because the engine isn't offering diverse
candidates. On NVIDIA Quantum / Quantum-2 switches with AR,
`ftree + AR` is the standard recommendation for AI training
clusters. AR is a vendor feature; cite NVIDIA docs for the exact
enablement commands and flags on the switch and SM side. The
enablement surface has two sides that must line up: the switch
firmware exposes AR through `ar_mgr` / NVOS / UFM policy (names
have changed across Quantum / Quantum-2 firmware tracks), and the
SM must be told via `opensm.conf` (or UFM policy) to emit the
multi-port forwarding tables AR needs. Learners must cite the
NVIDIA "Adaptive Routing" chapter for the specific switch firmware
and SM / UFM build they are configuring rather than copying example
flags from this write-up.

## 3. Validation steps

1. **Engine list justified against the installed OpenSM.**
   Learner ran `man opensm.conf` on the installed build and the
   list in the write-up matches.
2. **`ftree` acceptance proof.** After restart, `ibdiagnet
   --routing` reports `ftree` as the active engine and
   enumerates the root GUIDs; the fallback engine was *not*
   selected.
3. **Root-GUID file is non-empty and correct.** Verified via
   `ibswitches` and manual inspection.
4. **Three engines measured.** The report table has non-TBD
   entries for `ftree`, `updn`, and `minhop` (or three
   topology-appropriate engines, with the choice justified).
5. **`PortXmitWait` and `PortXmitDiscards` are extended
   (64-bit) counters.** Learner used `perfquery -x`.
6. **Routing change treated as disruptive.** The harness does
   not pretend `systemctl kill -s HUP opensm` changes the
   routing engine (it does not; it reloads partitions/qos only).
7. **AR handled separately.** AR is not conflated with the
   routing-engine selection.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|-----------|--------|----------|
| Engines table covers target topology + deadlock + balance | 15 % | All three columns real, not hand-waved |
| "When to pick" section names the AI-fat-tree default | 10 % | `ftree` with justification |
| `opensm.conf` uses `routing_engine ftree,…` with fallback | 10 % | Fallback present |
| `root-guid.conf` exists, is justified | 10 % | Learner explains root selection |
| Comparative measurement across ≥ 3 engines | 20 % | Table with real deltas |
| Pre/post extended-counter snapshots around each run | 10 % | Verified via script |
| Adaptive routing separated from engine selection | 10 % | Called out explicitly |
| Routing change treated as disruptive restart | 5 % | SIGHUP not used for engine change |
| Vendor-specific AR knobs flagged as such | 5 % | Not presented as upstream OpenSM |
| No invented numbers | 5 % | All quantitative claims measured |

Rejection triggers:

- Using `pkill -HUP opensmd` to "change engine" — it won't, and
  the writeup claiming it did is a signal the author didn't
  verify.
- Running `ftree` without a `root-guid.conf` and reporting the
  result as `ftree` (it will have fallen back).
- Quoting marketing numbers for AR improvement without a
  measurement.
- Conflating adaptive routing with the routing engine.

## 5. Common mistakes

- **Treating routing engines as interchangeable.** Each is
  built for a topology family; using `ftree` on an unstructured
  topology fails silently.
- **Forgetting `root_guid_file`.** `ftree` without a root-GUID
  list falls back to a less-balanced engine and the writeup
  that claims "we ran ftree" is wrong.
- **Changing routing engine via SIGHUP.** SIGHUP only reloads
  `partitions.conf` and `qos-policy.conf`. Engine change
  requires a restart and triggers a full sweep.
- **Running the comparison without a counter snapshot.** The
  `PortXmitWait` / `PortXmitDiscards` deltas are the whole point;
  without them, "we ran a workload and it was faster" doesn't
  support a routing decision.
- **Confusing adaptive routing with the routing engine.** They
  compose; they are not alternatives.
- **Testing on too few nodes.** A 2-node test can't exhibit the
  load-balancing differences — pick a workload with enough
  participants and up-links involved to make the engine's
  choices matter.
- **Not justifying the root-GUID selection.** Choosing leaf
  switches as roots breaks `ftree`'s up/down orientation; roots
  must be the top-of-tree switches.
- **Expecting `lash` or `nue` to be universally available.**
  Engine availability depends on OpenSM build; verify.
- **Assuming consistency across sweeps.** `reassign_lids FALSE`
  keeps LIDs stable; without it, the measurement cadence may
  reshuffle routes between runs.

## 6. References

Authoritative for this exercise:

- OpenSM source and man pages — `opensm(8)`, `opensm.conf(5)`,
  including the routing-engine section —
  https://github.com/linux-rdma/opensm.
- OpenSM "routing" subdirectory in the source tree — reference
  implementations of each engine with inline design comments.
- IBTA Volume 1 — routing, linear forwarding tables, SL/VL
  programming definitions.
- `infiniband-diags`: `ibdiagnet --routing`, `ibroute`,
  `ibtracert`, `smpquery`, `perfquery`.

Vendor documentation (labeled):

- NVIDIA "Adaptive Routing" chapter in the NVIDIA networking
  / Quantum switch OS docs — https://docs.nvidia.com/networking/
  (confirm against the firmware the fabric is running).
- NVIDIA UFM routing policy reference.

Work-packet-listed security sources (OWASP ML Top 10, MITRE
ATLAS, NIST AI RMF) do not apply and are not cited.
