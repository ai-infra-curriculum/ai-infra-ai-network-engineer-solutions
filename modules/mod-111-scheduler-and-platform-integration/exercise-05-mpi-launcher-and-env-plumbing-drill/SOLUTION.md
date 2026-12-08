# exercise-05: MPI Launcher and Env Plumbing Drill — Solution

## 1. Solution overview

An MPI job's correctness and performance are decided before the first
collective runs, by which launcher is invoked, which process-manager
protocol it uses to bootstrap ranks, and which environment variables
reach the ranks' processes. Getting this wrong produces three recurring
failure modes: (a) silent transport fallback — MPI reports TCP where
RDMA was expected and throughput is an order of magnitude low;
(b) partial rank-to-NIC mapping — half the GPUs use rail-0 and the
rest use the management NIC; (c) hangs on the first barrier because
the wire-up protocol (PMIx/PMI-2) did not complete.

This drill produces a single reference `sbatch` that uses `srun
--mpi=pmix` with explicit rail pinning, a parallel reference `mpirun`
command with the same semantics, and a plumbing checklist that lets
the learner prove the env actually reached rank N and the transport
actually selected is RDMA.

The target is a 4-node, 8-GPU-per-node job running `all_reduce_perf`
or `osu_bibw` over RoCEv2 (RoCE notes are flagged; the configuration
reads identically for InfiniBand except where marked).

## 2. Implementation

### 2.1 The two canonical launch paths

```text
                 ┌────────── slurm srun --mpi=pmix ───────────┐
                 │                                             │
 User sbatch ────┤                                             ├──► tasks
                 │                                             │
                 └── mpirun (OpenMPI) --mca pml ucx ──────────┘
```

For Slurm-native clusters, `srun --mpi=pmix` is the simplest correct
path: Slurm itself is the process manager, no SSH, no hostfile. For
sites that need `mpirun` features (dynamic process management,
specific MCA tuning), `mpirun` can be driven *under* `srun` using
Slurm as the back-end plm. Both are covered below.

### 2.2 Env variables — the plumbing contract

| Variable                            | Scope                      | Purpose                                                              |
| ----------------------------------- | -------------------------- | -------------------------------------------------------------------- |
| `OMPI_MCA_pml=ucx`                  | OpenMPI only               | Force UCX point-to-point messaging layer.                            |
| `OMPI_MCA_osc=ucx`                  | OpenMPI only               | Force UCX for one-sided (RMA) operations.                            |
| `OMPI_MCA_btl=^openib,tcp,vader`   | OpenMPI only               | Disable fallback BTLs so TCP cannot win silently.                    |
| `UCX_TLS=rc,cuda_copy,cuda_ipc`     | UCX                        | Allowed transports; `rc` on IB/RoCE, `cuda_*` for intra-node GPU.    |
| `UCX_NET_DEVICES=mlx5_0:1,...`     | UCX                        | Explicit HCA-to-rail mapping.                                        |
| `UCX_IB_GPU_DIRECT_RDMA=y`          | UCX                        | Enable GPUDirect RDMA on the UCX side.                               |
| `NCCL_IB_HCA=^mlx5_bond_0`          | NCCL                       | Exclude the management NIC; leave everything else.                   |
| `NCCL_IB_GID_INDEX=3`               | NCCL (RoCE only)           | Pick the RoCEv2 GID; do not set on native IB.                        |
| `NCCL_SOCKET_IFNAME=eth0`           | NCCL                       | Bootstrap socket (small messages); keep off the fabric.              |
| `NCCL_CROSS_NIC=0`                  | NCCL                       | Disallow a rank talking across rails; forces rail-local collectives. |
| `NCCL_P2P_LEVEL=NVL`                | NCCL                       | Intra-node P2P uses NVLink where present.                            |
| `NCCL_DEBUG=INFO`                   | NCCL                       | Needed for the validation evidence below.                            |
| `NCCL_DEBUG_SUBSYS=INIT,NET,ENV`    | NCCL                       | Scopes the debug output to the useful subsystems.                    |
| `CUDA_DEVICE_ORDER=PCI_BUS_ID`      | CUDA                       | Deterministic GPU numbering vs process rank.                         |
| `PMIX_MCA_gds=hash`                 | PMIx                       | Older default; set only if the PMIx server requires it.              |
| `SLURM_CPU_BIND=cores`              | Slurm                      | Pin each rank to its own core set.                                   |

InfiniBand delta: unset `NCCL_IB_GID_INDEX`, change `UCX_TLS` to
`rc,cuda_copy,cuda_ipc,dc_x` if DC transport is available, drop the
RoCE VLAN concerns.

### 2.3 Worked `srun --mpi=pmix` launch

```bash
#!/bin/bash
#SBATCH --job-name=env-plumbing-drill
#SBATCH --nodes=4
#SBATCH --ntasks-per-node=8
#SBATCH --gpus-per-node=8
#SBATCH --cpus-per-task=16
#SBATCH --exclusive
#SBATCH --time=00:30:00
#SBATCH --output=%x-%j.out

set -euo pipefail

# --- Transport selection (UCX / NCCL) ------------------------------
export UCX_TLS=rc,cuda_copy,cuda_ipc
export UCX_NET_DEVICES=mlx5_0:1,mlx5_1:1,mlx5_2:1,mlx5_3:1,\
mlx5_4:1,mlx5_5:1,mlx5_6:1,mlx5_7:1
export UCX_IB_GPU_DIRECT_RDMA=y

export NCCL_IB_HCA=^mlx5_bond_0
export NCCL_IB_GID_INDEX=3           # RoCEv2 only; IB: unset.
export NCCL_SOCKET_IFNAME=eth0
export NCCL_CROSS_NIC=0
export NCCL_P2P_LEVEL=NVL
export NCCL_DEBUG=INFO
export NCCL_DEBUG_SUBSYS=INIT,NET,ENV

export CUDA_DEVICE_ORDER=PCI_BUS_ID

# --- Binding --------------------------------------------------------
export SLURM_CPU_BIND=cores

# --- Launch ---------------------------------------------------------
srun \
  --mpi=pmix \
  --cpu-bind=cores \
  --gpu-bind=closest \
  ./rank_wrapper.sh \
    /opt/nccl-tests/build/all_reduce_perf -b 1M -e 4G -f 2 -g 1
```

`rank_wrapper.sh` (per-rank binding; keeps rail affinity deterministic):

```bash
#!/bin/bash
# Make every rank set CUDA/UCX to its own rail.
LOCAL=$SLURM_LOCALID              # 0..7 inside node
export CUDA_VISIBLE_DEVICES=$LOCAL
# Each rank uses one rail NIC, chosen by local rank.
export UCX_NET_DEVICES=mlx5_${LOCAL}:1
exec "$@"
```

Decision rationale:

1. **`--mpi=pmix` beats `--mpi=pmi2` and `--mpi=none`.** PMIx is what
   modern OpenMPI/UCX expect; PMI-2 works but limits the richness of
   the wire-up handshake. `--mpi=none` forces the app to find its own
   process manager and is only useful for non-MPI parallel apps.
2. **`--cpu-bind=cores` and `--gpu-bind=closest`.** Without these,
   tasks drift between cores and the NIC-to-core PCIe path can run
   over a QPI/UPI hop, which costs ~1 µs per op and surfaces as
   mysterious latency variance.
3. **Per-rank `UCX_NET_DEVICES`.** The job-level var sets the *pool*
   of rails; the per-rank wrapper pins each rank to *its* rail. This
   is what "rail-optimised" means at the process level.
4. **`NCCL_CROSS_NIC=0` plus `NCCL_IB_HCA=^mlx5_bond_0`.** Together
   these prevent NCCL from "repairing" a bad topology by crossing
   rails — repairs hide the underlying wiring bug and make performance
   non-reproducible.

### 2.4 Worked `mpirun` equivalent (OpenMPI)

```bash
mpirun \
  --mca pml ucx \
  --mca osc ucx \
  --mca btl ^openib,tcp,vader,self \
  --bind-to core \
  --map-by ppr:8:node:PE=16 \
  --report-bindings \
  -x UCX_TLS \
  -x UCX_NET_DEVICES \
  -x UCX_IB_GPU_DIRECT_RDMA \
  -x NCCL_IB_HCA \
  -x NCCL_IB_GID_INDEX \
  -x NCCL_SOCKET_IFNAME \
  -x NCCL_CROSS_NIC \
  -x NCCL_P2P_LEVEL \
  -x NCCL_DEBUG \
  -x NCCL_DEBUG_SUBSYS \
  -x CUDA_DEVICE_ORDER \
  --hostfile $SLURM_JOB_NODELIST.hostfile \
  ./rank_wrapper.sh /opt/nccl-tests/build/all_reduce_perf \
    -b 1M -e 4G -f 2 -g 1
```

Decisions that differ from the `srun` form:

- `--mca pml ucx --mca osc ucx --mca btl ^...` is the explicit way to
  *force* UCX in OpenMPI. Without these three, OpenMPI will scan
  available PMLs/BTLs and may select `ob1`+`openib` or `tcp` based on
  what it finds first.
- `--bind-to core --map-by ppr:8:node:PE=16` sets 8 processes per
  node, 16 cores per process. Mirrors the Slurm binding; if you omit
  it, OpenMPI defaults bind more loosely.
- Each env var must be listed with `-x NAME` — OpenMPI does *not*
  propagate arbitrary variables. This is the single most common env
  plumbing bug.
- `--report-bindings` prints the per-rank CPU mask; drop this once
  bindings are confirmed, as it is noisy at scale.

### 2.5 Validation harness

Attach to the submission a two-step evidence script:

```bash
# Step 1: prove env reached rank N.
srun --mpi=pmix -n 32 -N 4 bash -c '
  echo "rank=$SLURM_PROCID node=$SLURMD_NODENAME"
  echo "  UCX_TLS=$UCX_TLS"
  echo "  UCX_NET_DEVICES=$UCX_NET_DEVICES"
  echo "  CUDA_VISIBLE_DEVICES=$CUDA_VISIBLE_DEVICES"
  echo "  NCCL_IB_HCA=$NCCL_IB_HCA"
' | sort

# Step 2: prove transport chosen is RDMA.
grep -E 'NET/IB|UCX .*(rc|dc)' $SLURM_JOB_NAME-$SLURM_JOB_ID.out \
   | head -32
```

Expected output: every rank shows its own `UCX_NET_DEVICES=mlx5_K:1`
where K matches `SLURM_LOCALID`; the NCCL log contains eight
`NCCL INFO NET/IB: Using interface mlx5_N:1` lines per node.

## 3. Validation steps

A reviewer should be able to reproduce all of:

1. `env | sort` snapshot from the submission shows every var in §2.2
   that applies, with site-correct values.
2. The Step-1 harness output confirms *every* rank received the env;
   no rank defaults to `UCX_NET_DEVICES=all`.
3. `NCCL_DEBUG=INFO` log shows `NET/IB` for all expected rails. No
   `NET/Socket` lines appear for data-plane traffic (control-plane
   bootstrap over socket is expected and fine).
4. `ibv_devinfo` output from one rank's container/env lists the
   `active_mtu`, `link_layer` (Ethernet for RoCE, InfiniBand for IB),
   and `active_speed` consistent with the fabric spec.
5. `all_reduce_perf -b 1M -e 4G` bandwidth is attached; max in-flight
   bandwidth per rank is a plausible fraction of the per-rail line
   rate. Specific numbers are site-dependent — the submission must
   report both the number and the theoretical ceiling, not just the
   number.
6. Removing `NCCL_CROSS_NIC=0` reproduces a degenerate run; the
   submission should include the contrastive log at least once.
7. A dry run with `--mpi=none` and the same wrapper fails to bootstrap
   — included as proof the PMIx handshake is needed.

## 4. Rubric / review checklist

| #   | Criterion                                                                                               | Weight |
| --- | ------------------------------------------------------------------------------------------------------- | ------ |
| R1  | Launcher pick (`srun --mpi=pmix` or `mpirun`) justified against the environment (Slurm-native vs K8s).  | 10%    |
| R2  | Required env vars (UCX, NCCL, CUDA) are enumerated with purpose and set in the job script, not image.   | 15%    |
| R3  | Per-rank rail pinning (wrapper or equivalent) sets `UCX_NET_DEVICES` to a single rail per local rank.   | 15%    |
| R4  | `--mca pml ucx` + `--mca btl ^...` (OpenMPI) or `--mpi=pmix` (Slurm) is explicit; no silent fallback.   | 10%    |
| R5  | Every env var is forwarded (OpenMPI `-x` list or Slurm env inheritance); forwarding is verified.        | 10%    |
| R6  | CPU and GPU binding are set (`--cpu-bind`, `--gpu-bind`, or `--bind-to/--map-by`).                      | 10%    |
| R7  | `NCCL_DEBUG=INFO` log attached; shows `NET/IB` on every expected rail per rank.                        | 10%    |
| R8  | Transport mode confirmed (RoCEv2 GID index set, or IB and GID left unset) — matches the fabric.         | 5%     |
| R9  | At least one contrastive failure case documented (missing `-x`, wrong GID, `--mpi=none`).              | 10%    |
| R10 | Bandwidth result reported with its theoretical ceiling, not in isolation.                              | 5%     |

Pass bar: ≥ 70% total *and* R2, R3, R7 all scored.

## 5. Common mistakes

- **Forgetting `-x` for OpenMPI.** The job script sets a dozen env
  vars; without `-x NAME` they vanish on launch and NCCL picks TCP.
  `srun` propagates by default, but `mpirun` does not.
- **Setting `UCX_NET_DEVICES` to the pool and stopping there.**
  All ranks then race for the same rail; throughput looks fine for a
  single rank but degrades per rank as the job scales.
- **Setting `NCCL_IB_GID_INDEX=3` on an InfiniBand fabric.** On native
  IB there is no GID 3 (RoCEv2's default); NCCL retries, logs
  warnings, and falls back to socket. The var is RoCE-specific.
- **Leaving BTL fallbacks enabled in OpenMPI.** `--mca btl ^openib,tcp,vader,self`
  is required even in UCX-only builds; without it, a corner case can
  select a non-UCX BTL on first-message.
- **Using `--mpi=pmi2` where `pmix` is available.** pmi2 works, but
  misses PMIx-specific wire-up extensions UCX uses for fast rendezvous.
- **Binding CPUs without binding GPUs.** Rank-to-GPU mapping drifts;
  the "closest" GPU may not be the one on the same PCIe switch as the
  bound NIC. Use `--gpu-bind=closest` (Slurm) or `--map-by ppr:...:PE`
  with GPU affinity wrappers.
- **Setting `NCCL_IB_HCA=mlx5_0`**. Pins *all* ranks to rail-0 instead
  of letting NCCL distribute across rails. Use an exclusion list
  (`^mlx5_bond_0`) or the colon-separated inclusion list that lets
  NCCL still round-robin.
- **Trusting `nvidia-smi topo -m` without checking
  `/sys/class/infiniband/*/device`.** The GPU-to-NIC map should be
  verified against PCIe topology; do not assume mlx5_K pairs with
  GPU K by name.

## 6. References

- SchedMD, *Slurm MPI/PMIx Guide* —
  <https://slurm.schedmd.com/mpi_guide.html>
- SchedMD, `srun(1)` manual page — `--mpi`, `--cpu-bind`,
  `--gpu-bind`, env propagation:
  <https://slurm.schedmd.com/srun.html>
- Open MPI, *Running Open MPI jobs (`mpirun(1)`)* — `--mca`, `-x`,
  `--bind-to`, `--map-by`:
  <https://docs.open-mpi.org/en/main/launching-apps/mpirun.html>
- Open MPI, *UCX point-to-point message layer (pml/ucx)* —
  <https://docs.open-mpi.org/en/main/tuning-apps/networking/ucx.html>
- OpenUCX, *Environment variables* reference —
  <https://openucx.readthedocs.io/en/master/faq.html>
- NVIDIA, *NCCL* environment reference — all `NCCL_*` variables:
  <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html>
- NVIDIA, *NCCL Developer Guide* — transport selection and topology
  interpretation:
  <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/index.html>
- PMIx project documentation —
  <https://pmix.github.io/standard>

<!-- Source-policy note: the role-level approved sources (OWASP ML Top
10, MITRE ATLAS, NIST AI RMF) address AI system risk and do not cover
MPI launch mechanics. Official SchedMD, Open MPI, OpenUCX, NVIDIA
NCCL, and PMIx documentation above are the authoritative references
for this topic. -->
