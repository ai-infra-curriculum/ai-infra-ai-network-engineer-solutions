# exercise-01: Slurm Topology Conf Authoring — Solution

## 1. Solution overview

Slurm has no native understanding of the fabric topology. Without a
`topology.conf`, the controller selects the lowest-weighted idle nodes
and lets the job run wherever they happen to land, which for a tightly
coupled all-reduce job regularly produces placements that cross spines
when a leaf-local placement was available. The fix is the `topology/*`
plugin family: `topology/tree` describes the fabric as a hierarchy of
switches and `topology/block` describes it as a set of planar blocks
(introduced in Slurm 23.11 for fat-tree/rail builds). Either plugin
makes the backfill scheduler prefer nodes that share the deepest common
switch.

This solution produces a worked `topology.conf` for a representative
AI-training pod, explains the decisions behind each line, shows how to
validate that the plugin is honoured, and gives a grading rubric for
learner submissions. The reference pod below is deliberately small
enough to reason about on paper but large enough that at least one
scheduling decision is non-trivial.

### Reference physical topology

- 128 GPU nodes, 8 GPUs per node, one NIC per GPU (8 "rails").
- 8 leaf switches. Each leaf hosts rail-0..rail-7 ports from 16 nodes
  → 128 ports per leaf per rail × 8 rails (rail-optimised wiring).
- 2 spine switches. Each spine is reached by every leaf.
- Hostnames `gpu001..gpu128`, grouped onto leaves in blocks of 16.

This is the canonical rail-optimised fat-tree described in the
NVIDIA/Mellanox reference topologies and the standard Slurm topology
examples.

## 2. Implementation

### 2.1 slurm.conf plugin selection

In `slurm.conf`:

```ini
# Leaf/spine hierarchy; good general-purpose choice.
TopologyPlugin=topology/tree

# Scheduler must be able to pack by topology, not just by bitmap order.
SchedulerType=sched/backfill
SelectType=select/cons_tres
SelectTypeParameters=CR_Core_Memory
```

Pick `topology/block` instead of `topology/tree` only if (a) the fabric
is a pure non-blocking fat-tree built in planar "blocks" and (b) the
site is on Slurm ≥ 23.11. `topology/tree` is the safe default and is
what this solution writes.

### 2.2 topology.conf for the reference pod

File: `/etc/slurm/topology.conf` (same path on every controller and
every compute node — Slurm does not distribute it for you).

```ini
# -----------------------------------------------------------------------
# Rail-optimised two-tier fat tree, 128 GPU nodes, 8 leaves, 2 spines.
# Hostnames follow gpuNNN, grouped 16 per leaf.
# -----------------------------------------------------------------------

# Leaf switches: each leaf is the common ancestor for 16 nodes.
SwitchName=leaf01 Nodes=gpu[001-016]
SwitchName=leaf02 Nodes=gpu[017-032]
SwitchName=leaf03 Nodes=gpu[033-048]
SwitchName=leaf04 Nodes=gpu[049-064]
SwitchName=leaf05 Nodes=gpu[065-080]
SwitchName=leaf06 Nodes=gpu[081-096]
SwitchName=leaf07 Nodes=gpu[097-112]
SwitchName=leaf08 Nodes=gpu[113-128]

# Spine switches: each spine aggregates all leaves (every leaf uplinks
# to every spine in a rail-optimised fat tree, so both spines list all
# eight leaves).
SwitchName=spine01 Switches=leaf[01-08]
SwitchName=spine02 Switches=leaf[01-08]

# Virtual root: makes the tree single-rooted so the plugin does not
# emit a "multiple top-level switches" warning in slurmctld.log.
SwitchName=core   Switches=spine[01-02]
```

Design notes, keyed to the decisions a learner must justify:

1. **One `SwitchName` entry per physical leaf, not per rail.** The
   plugin takes a single logical graph; representing rails as separate
   switches would double-count every node and defeat backfill. Rail
   optimisation is handled at the NIC/NCCL layer, not inside
   `topology.conf`.
2. **Compressed hostlists** (`gpu[001-016]`) match Slurm's standard
   hostlist grammar, keep the file reviewable, and are what
   `scontrol show topology` echoes back.
3. **Every leaf has a Nodes= line; every non-leaf has a Switches=
   line.** Mixing children types inside one SwitchName is invalid; the
   `scontrol` parser rejects it.
4. **Single virtual root (`core`).** Slurm permits multiple top-level
   switches, but when every spine already reaches every leaf, adding
   an explicit root removes ambiguity and keeps future spine additions
   additive instead of structural.
5. **No `LinkSpeed=` on any switch.** Weights are only meaningful when
   leaf uplink bandwidth is asymmetric; a uniform fat-tree does not
   need them, and wrong weights are worse than none.

### 2.3 Submitting a topology-aware job

```bash
# Ask the controller to colocate 32 nodes at the deepest switch
# possible (i.e., prefer two full leaves, then four, etc.).
sbatch \
  --nodes=32 \
  --ntasks-per-node=8 \
  --gpus-per-node=8 \
  --switches=2@00:30:00 \
  --exclusive \
  train.sbatch
```

`--switches=2@00:30:00` tells the backfill scheduler to look for a
placement that spans ≤ 2 leaf switches and wait up to 30 minutes for
such a placement before giving up and taking a worse one. The
`@HH:MM:SS` grace term is documented on the `sbatch`/`salloc` man page
and is the lever learners most often miss.

### 2.4 Rail-pinning (optional extension)

Rail-optimised wiring is enforced at launch time, not in
`topology.conf`. The typical wiring:

```bash
# Example SBATCH prolog; each rank on local GPU k uses NIC mlx5_k.
export NCCL_IB_HCA=^mlx5_bond_0            # exclude mgmt NIC
export UCX_NET_DEVICES=mlx5_0:1,mlx5_1:1,mlx5_2:1,mlx5_3:1,\
mlx5_4:1,mlx5_5:1,mlx5_6:1,mlx5_7:1
```

Document this in the SBATCH template, not in `topology.conf`; mixing
the two is the single most common authoring error.

## 3. Validation steps

A learner submission passes if a reviewer can reproduce all of:

1. `scontrol show topology` on a controller running the submitted
   `topology.conf` lists every leaf, every spine, and the root with
   the correct child counts and no warnings.
2. `sinfo -o '%N %T %f'` shows every node present in exactly one leaf
   entry; no node appears twice.
3. A test job `sbatch --nodes=16 --switches=1@00:05:00` submitted when
   two full leaves are idle is scheduled onto one leaf (job's
   `NodeList` falls entirely within one leaf's `Nodes=` span).
4. The same job with `--nodes=48` (larger than one leaf) is scheduled
   across the smallest number of leaves that can satisfy it — in this
   topology, three leaves — never more.
5. `slurmctld.log` contains no `error:` or `topology:` warnings on
   startup; a parse failure here is fatal at job-submit time, not at
   daemon start.
6. A diff between submitted `topology.conf` and the file deployed on
   every compute node (`srun -N <all> cat /etc/slurm/topology.conf`)
   is empty. The plugin requires byte-identical configs cluster-wide.

## 4. Rubric / review checklist

| #  | Criterion                                                                                       | Weight |
| -- | ---------------------------------------------------------------------------------------------- | ------ |
| R1 | `TopologyPlugin=topology/tree` (or `topology/block` with justification) is set in `slurm.conf`. | 10%    |
| R2 | Every compute node appears under exactly one leaf `Nodes=` line.                               | 15%    |
| R3 | Hierarchy is single-rooted or justified as deliberately multi-rooted.                           | 10%    |
| R4 | Leaves and spines use `Nodes=` and `Switches=` respectively (never mixed).                     | 10%    |
| R5 | Hostlist expressions are compressed and parse with `scontrol show hostlist`.                   | 10%    |
| R6 | Submitter supplied an SBATCH example using `--switches=N@wait` with a non-zero wait.           | 15%    |
| R7 | Rail/NIC pinning is documented *outside* `topology.conf` (prolog, SBATCH, or NCCL config).     | 10%    |
| R8 | `scontrol show topology` output is attached and matches the written config.                    | 10%    |
| R9 | No invented `LinkSpeed=` or weight values, or weights are backed by asymmetric uplink evidence. | 10%    |

Pass bar: ≥ 70% total *and* R2 and R4 both scored (these two guarantee
a parsable, correct graph).

## 5. Common mistakes

- **Expressing rails as switches.** Nodes end up listed eight times
  and backfill picks them one rail at a time. Topology is per-fabric,
  not per-rail.
- **Omitting the virtual root on a multi-spine fabric.** `slurmctld`
  tolerates multiple roots but logs a warning and the tree-walking
  cost grows; add a `core` switch.
- **Unequal child sets between spines.** Writing
  `SwitchName=spine01 Switches=leaf[01-04]` and
  `SwitchName=spine02 Switches=leaf[05-08]` turns a non-blocking
  fat-tree into two disjoint pods; a job crossing them will not find a
  common ancestor and the plugin falls back to least-busy placement.
- **Forgetting that `topology.conf` must match on every node.** Slurm
  uses the file to describe the allocation set, not just the
  controller view; a drifted file will reject or mis-place jobs with a
  cryptic error.
- **Setting weights from guesses.** `LinkSpeed=` is meaningful only
  with an asymmetric fabric. Guessed weights make backfill prefer
  "cheap" paths that do not exist.
- **Using `--switches=N` without a wait term.** Without `@HH:MM:SS`,
  the scheduler treats the switch count as a hard constraint and jobs
  pend indefinitely when the cluster is busy. Always pair it with a
  grace period.
- **Treating `topology.conf` as a replacement for `GresTypes`/NIC
  pinning.** The plugin places nodes; it does not pin tasks to rails.
  Rail affinity is set by UCX/NCCL env vars at launch.

## 6. References

- SchedMD, *Slurm Network Topology Guide* —
  <https://slurm.schedmd.com/topology.html>
- SchedMD, `topology.conf(5)` manual page —
  <https://slurm.schedmd.com/topology.conf.html>
- SchedMD, `slurm.conf(5)` manual page, sections `TopologyPlugin`,
  `SchedulerType`, `SelectType` —
  <https://slurm.schedmd.com/slurm.conf.html>
- SchedMD, `sbatch(1)` manual page, `--switches` option —
  <https://slurm.schedmd.com/sbatch.html>
- SchedMD, `scontrol(1)` manual page, `show topology` subcommand —
  <https://slurm.schedmd.com/scontrol.html>
- SchedMD release notes for `topology/block` (Slurm 23.11) —
  <https://slurm.schedmd.com/news.html>

<!-- Source-policy note: the role-level approved sources (OWASP ML Top
10, MITRE ATLAS, NIST AI RMF) address AI system risk and do not cover
scheduler configuration. Official SchedMD documentation is the
authoritative source for this topic and is used throughout. -->
