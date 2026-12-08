# exercise-02: Pyxis / Enroot Container Launch Drill — Solution

## 1. Solution overview

Pyxis is a SPANK plugin for Slurm that lets `srun`/`sbatch` take
`--container-image=` and `--container-mounts=` flags and runs the
step inside an Enroot container. Enroot is NVIDIA's unprivileged
container runtime; it imports an OCI/Docker image into a flat chroot
rootfs and injects the host's NVIDIA driver, NIC devices, and (where
configured) NCCL/OFI topology hints at container start.

The drill is pass-through plumbing: the learner must demonstrate that a
single-container step (`srun --container-image=... nvidia-smi`) and a
multi-node training step (`srun --mpi=pmix --container-image=...
all_reduce_perf`) both (a) launch, (b) see the correct number of GPUs,
(c) can reach every GPU-rail NIC, and (d) reach each other over the
fabric using NCCL — without privileged execution and without the user
touching the host.

This solution gives a reference `enroot.conf`/`enroot.conf.d/` layout,
a reference Pyxis SPANK configuration, two worked `srun`
invocations (single-node sanity and multi-node NCCL), and a validation
script. It is agnostic to which container registry the image comes
from.

## 2. Implementation

### 2.1 Host-side one-time install (audit, do not re-install)

The admin install is a precondition, not part of the learner's hand-in,
but the submission must cite the exact file paths it depends on:

| File / path                                                 | Purpose                                                                  |
| ----------------------------------------------------------- | ------------------------------------------------------------------------ |
| `/usr/lib/x86_64-linux-gnu/slurm/spank_pyxis.so` (or equiv) | Pyxis SPANK plugin shared object.                                        |
| `/etc/slurm/plugstack.conf.d/pyxis.conf`                    | `required /path/to/spank_pyxis.so` enabling line.                        |
| `/etc/enroot/enroot.conf`                                   | Enroot global defaults (cache, data, mount templates).                   |
| `/etc/enroot/mounts.d/*.fstab`                              | Mounts injected into every container (`/etc/passwd`, fabric libs, etc.). |
| `/etc/enroot/hooks.d/*.sh`                                  | Hooks run at container start (NVIDIA, Mellanox/OFI, PMIx).               |
| `/etc/nvidia-container-runtime/config.toml`                 | Config consumed by the `99-nvidia.sh` Enroot hook.                       |

`srun --container-image=...` fails with "spank: required plugin not
loaded" if `plugstack.conf.d/pyxis.conf` is missing — the submission
must capture this failure mode as part of its pre-flight.

### 2.2 enroot.conf reference (site defaults)

`/etc/enroot/enroot.conf` (comment-only lines trimmed for clarity):

```sh
# Where Enroot stores imported images (shared, read-mostly).
ENROOT_CACHE_PATH   /var/cache/enroot

# Per-user scratch space for the live container rootfs and overlay.
# Must be local to the node and be writable by the user. Putting this
# on the parallel FS kills startup latency.
ENROOT_DATA_PATH    /raid/enroot/${UID}

# Temporary unpack space. Same locality rule as DATA.
ENROOT_TEMP_PATH    /raid/enroot/tmp

# Match UID/GID of the submitting user inside the container.
ENROOT_REMAP_ROOT   no
ENROOT_ROOTFS_WRITABLE no

# Use the userns-based unshare path; no setuid root.
ENROOT_ALLOW_SUPERUSER no
```

`/etc/enroot/mounts.d/00-common.fstab` — host paths every container
sees:

```
# source    target    type   options
/etc/passwd /etc/passwd none  x-create=file,bind,ro,nosuid,nodev
/etc/group  /etc/group  none  x-create=file,bind,ro,nosuid,nodev
# PMIx/OpenMPI runtime wire protocol — bound in from host so launcher
# and in-container MPI speak the same ABI.
/opt/pmix   /opt/pmix   none  x-create=dir,bind,ro,nosuid,nodev
```

`/etc/enroot/hooks.d/50-slurm-pmix.sh` (illustrative — real contents are
site-specific):

```sh
#!/bin/sh
# Propagate the PMIx server socket and job env into the container so
# the in-container MPI launches can bootstrap through Slurm's PMIx.
if [ -n "$SLURM_JOB_ID" ]; then
    echo "PMIX_SERVER_URI3=$PMIX_SERVER_URI3" >> "$ENROOT_ENVIRON"
    echo "PMIX_SYSTEM_TMPDIR=$PMIX_SYSTEM_TMPDIR" >> "$ENROOT_ENVIRON"
    echo "SLURM_JOB_ID=$SLURM_JOB_ID" >> "$ENROOT_ENVIRON"
fi
```

NVIDIA ships a `99-nvidia.sh` hook with the Enroot package; that hook
is what pulls in the driver libraries, `nvidia-smi`, and the GPU
device nodes. The submission should not duplicate it, only note that
it must be enabled.

### 2.3 Single-node sanity launch

```bash
# Simplest possible hand-in; proves image pulls, Enroot imports, and
# NVIDIA hook injects the driver.
srun --partition=ai \
     --gres=gpu:8 \
     --container-image=nvcr.io#nvidia/pytorch:24.07-py3 \
     --container-mounts=/scratch:/scratch \
     bash -c 'nvidia-smi -L && ls -l /dev/infiniband'
```

Expected output: 8 GPU lines from `nvidia-smi -L` and 8 (or more)
`uverbs*` / `rdma_cm` device nodes inside the container. If the `ls`
line is empty the container is isolated from the fabric — the
`--container-mounts` for `/dev/infiniband` is normally provided by
Enroot's hooks; if the hook is off, add `/dev/infiniband` explicitly.

### 2.4 Multi-node NCCL launch (the real drill)

```bash
#!/bin/bash
#SBATCH --job-name=nccl-aro
#SBATCH --nodes=4
#SBATCH --ntasks-per-node=8
#SBATCH --gpus-per-node=8
#SBATCH --exclusive
#SBATCH --time=00:15:00

# NCCL env: use IB, pin each rank to its rail NIC, keep socket
# bootstrap off the fabric.
export NCCL_IB_HCA=^mlx5_bond_0           # exclude mgmt NIC
export NCCL_SOCKET_IFNAME=ens  # bootstrap over mgmt, not IB
export NCCL_DEBUG=INFO
export NCCL_IB_GID_INDEX=3                # RoCEv2 default; IB: unset

# UCX wants the explicit rail map; NCCL will match it.
export UCX_NET_DEVICES=mlx5_0:1,mlx5_1:1,mlx5_2:1,mlx5_3:1,\
mlx5_4:1,mlx5_5:1,mlx5_6:1,mlx5_7:1

srun \
  --mpi=pmix \
  --container-image=nvcr.io#nvidia/pytorch:24.07-py3 \
  --container-mounts=/scratch:/scratch,/opt/pmix:/opt/pmix \
  --container-env=NCCL_IB_HCA,NCCL_SOCKET_IFNAME,NCCL_DEBUG,\
NCCL_IB_GID_INDEX,UCX_NET_DEVICES \
  /opt/nccl-tests/build/all_reduce_perf -b 1M -e 4G -f 2 -g 1
```

Decision rationale:

1. `--mpi=pmix` tells Slurm to bootstrap each task through the PMIx
   server that the controller launched on each node. This is the
   current best practice; `--mpi=pmi2` is legacy and does not support
   the richer wire-up used by newer UCX/OpenMPI builds.
2. `--container-env=` is the recommended way to forward NCCL/UCX env
   vars. Without it, only env vars Pyxis explicitly knows about are
   propagated; NCCL-specific names are not in that list.
3. `--container-mounts=/opt/pmix:/opt/pmix` pulls the host PMIx into
   the container so the in-image MPI loads a server-matching client.
   Not doing this is the single most common cause of "process wire-up
   hangs for 5 minutes then dies" symptoms.
4. GPU/NIC visibility is provided by the Enroot NVIDIA hook; no
   explicit `--device=` flags are needed and none exist in Pyxis.

### 2.5 Container image prep notes (pass-through)

The container image must:

- Ship an MPI linked against the *same* PMIx major.minor as the host
  (`pmix_info -c` on host vs `ompi_info --param pmix all --level 9`
  in the container).
- Not set `LD_LIBRARY_PATH` in a way that shadows the injected
  `/usr/lib/x86_64-linux-gnu/libnvidia-*` libraries.
- Contain NCCL built against a CUDA version that is driver-compatible
  with the host's driver (forward compatible, not strictly matched).

## 3. Validation steps

A learner submission is valid if a reviewer can reproduce all of:

1. `srun --container-image=... nvidia-smi -L` on a single node returns
   the expected GPU count with no driver-mismatch warnings.
2. `srun --container-image=... cat /proc/self/status | grep Cap` shows
   no elevated capabilities beyond what Slurm itself grants — proving
   Enroot ran unprivileged.
3. `ls /dev/infiniband` inside the container lists the same
   `uverbs*`/`rdma_cm` nodes visible on the host.
4. The 4-node `all_reduce_perf` job completes, prints a bandwidth
   table for each message size, and `NCCL_DEBUG=INFO` shows the
   `NCCL INFO NET/IB: Using ...` lines for all eight rails on every
   rank.
5. `scontrol show job <jobid>` shows the SPANK/Pyxis options were
   recorded (`Features`/`Comment` or Pyxis-specific job options
   depending on Slurm version).
6. `enroot list` on each node shows no leftover rootfs for the test
   user after job completion (Enroot cleans up on exit; residue means
   a hook failed).

## 4. Rubric / review checklist

| #  | Criterion                                                                                                            | Weight |
| -- | -------------------------------------------------------------------------------------------------------------------- | ------ |
| R1 | Pre-flight verifies Pyxis plugin loaded (`plugstack.conf.d/pyxis.conf`) and `enroot version` is reported.            | 10%    |
| R2 | `enroot.conf` sets `ENROOT_DATA_PATH` to node-local storage, not shared FS, with rationale.                           | 10%    |
| R3 | `mounts.d/*.fstab` and `hooks.d/*.sh` are version-controlled and the submission links to them.                       | 10%    |
| R4 | Single-node `srun` launch produces `nvidia-smi -L` and `/dev/infiniband` evidence.                                    | 15%    |
| R5 | Multi-node `srun` uses `--mpi=pmix` (or justified alternative) and `--container-env=` lists every forwarded var.      | 15%    |
| R6 | NCCL/UCX env plumbing matches rail map and is documented inside SBATCH, not baked into the image.                     | 10%    |
| R7 | `all_reduce_perf` bandwidth log is attached; NCCL `INFO NET/IB` lines show every expected rail per rank.              | 15%    |
| R8 | Submission identifies at least one failure mode (PMIx ABI drift, missing hook, misforwarded env) and how to detect it. | 10%    |
| R9 | No elevated capabilities / no `--privileged`-style escape; Enroot runs unprivileged.                                  | 5%     |

Pass bar: ≥ 70% total *and* R5 and R7 both scored.

## 5. Common mistakes

- **Baking NCCL/UCX env vars into the image.** The image is portable;
  the fabric is not. Env vars must be set per-site in SBATCH/prolog
  and passed via `--container-env=`.
- **Not forwarding env with `--container-env=`.** Pyxis strips most
  env on entry. Without the flag, `NCCL_IB_HCA` etc. silently vanish
  and NCCL picks the wrong (or no) NIC.
- **PMIx ABI mismatch.** In-container OpenMPI linked against PMIx 3.x
  will hang talking to a PMIx 4.x server. Always bind-mount the host's
  PMIx or rebuild the image against the matching version.
- **Using `--mpi=none` with an MPI app.** Slurm will launch the
  processes but the PMIx server is not injected; MPI defaults to
  looking for `mpirun`, which is not present, and the job hangs.
- **Placing `ENROOT_DATA_PATH` on the parallel filesystem.** Enroot
  then writes the container rootfs over the fabric for every rank;
  startup time balloons from seconds to minutes. Keep it on local
  NVMe.
- **Running the step as root.** Pyxis supports it, Enroot doesn't
  require it, and most sites disable it. Audit `cat /proc/self/status
  | grep ^Uid` in the container.
- **Relying on image NVIDIA libraries.** The container should ship
  CUDA tooling but not the driver; the driver and `nvidia-smi` are
  injected by the Enroot NVIDIA hook from the host. Shipping a
  conflicting driver in the image breaks `libcuda.so` resolution.
- **Forgetting `--gres=gpu:N`.** Without it Slurm allocates no GPUs
  and the container's `nvidia-smi` prints "No devices found"; the
  learner then wrongly blames the hook.

## 6. References

- NVIDIA, *Pyxis* project README — flag semantics (`--container-*`,
  `--container-env`) and SPANK integration:
  <https://github.com/NVIDIA/pyxis>
- NVIDIA, *Enroot* documentation — configuration variables, hooks,
  mounts, and security model:
  <https://github.com/NVIDIA/enroot/blob/master/doc/configuration.md>
- NVIDIA, *Enroot* hooks reference (`99-nvidia.sh` behaviour):
  <https://github.com/NVIDIA/enroot/blob/master/doc/standard-hooks.md>
- SchedMD, *Slurm MPI/PMIx integration guide* —
  <https://slurm.schedmd.com/mpi_guide.html>
- SchedMD, `srun(1)` manual page — `--mpi`, `--gres`, SPANK option
  propagation:
  <https://slurm.schedmd.com/srun.html>
- NVIDIA, *NCCL* environment reference — `NCCL_IB_HCA`,
  `NCCL_SOCKET_IFNAME`, `NCCL_DEBUG`:
  <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html>
- OpenUCX, *UCX environment variables*:
  <https://openucx.readthedocs.io/en/master/faq.html>

<!-- Source-policy note: the role-level approved sources (OWASP ML Top
10, MITRE ATLAS, NIST AI RMF) do not substantively cover container
launch mechanics. Official NVIDIA (Pyxis, Enroot, NCCL) and SchedMD
documentation above are the authoritative references for this topic. -->
