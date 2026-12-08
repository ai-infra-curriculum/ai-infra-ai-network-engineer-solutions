# exercise-05 — MPI and NCCL Coexistence Drill · Reference Solution

## 1. Solution overview

MPI and NCCL solve overlapping problems but are not substitutes. The widely
accepted deployment pattern is:

- **MPI runs the launcher and the host-side control plane** — rank layout,
  world size, process placement, bootstrap of a NCCL unique ID.
- **NCCL runs the GPU-to-GPU data plane** — gradient all-reduce, parameter
  broadcast, embedding all-gather.

This exercise builds the minimal working example of that split, plus the
operational guardrails that make the pattern safe on production fabrics.

Reference artefacts in this directory:

- `nccl_mpi_allreduce.cu` — a self-contained C/CUDA program that takes an MPI
  world, elects rank 0 to generate a `ncclUniqueId`, broadcasts it over MPI,
  and runs a NCCL all-reduce on each rank's GPU.
- `run.sh` — an SLURM/`mpirun` wrapper that sets safe env vars for both MPI
  and NCCL.
- `Makefile` — builds the example against a NCCL + MPI install.

(Implementation is listed inline in §2; drop into the files when the solution
is applied to the repo.)

## 2. Worked answer

### 2.1 Design choices and rationale

| Decision | Choice | Rationale |
|---|---|---|
| Launcher | `mpirun` / `srun --mpi=pmix` | Standard job-launch primitive on HPC clusters; integrates with schedulers. |
| Rank assignment | one MPI rank per GPU | NCCL communicator maps 1:1 to MPI world, simplest and matches most frameworks. |
| GPU binding | `cudaSetDevice(local_rank)` before `ncclCommInitRank` | NCCL requires the current CUDA device to be the GPU owned by this rank. |
| NCCL unique ID exchange | `ncclGetUniqueId` on rank 0, `MPI_Bcast` to all | Documented pattern in the NCCL examples; avoids file-based rendezvous. |
| Data plane | NCCL, not MPI | GPU-aware MPI still exists, but for DL collectives NCCL is near-vendor-optimal and framework-native. |
| Error handling | Check `MPI_SUCCESS` and `ncclSuccess` on every call | Silent failures in bootstrap cause the worst hang categories (see exercise-03). |
| Threading | `MPI_THREAD_MULTIPLE` is **not** required for this pattern | NCCL and this bootstrap are single-threaded per rank. Only enable if the framework itself needs it. |

### 2.2 `nccl_mpi_allreduce.cu` (reference implementation)

```c
// Build:  mpicxx -O2 -std=c++17 nccl_mpi_allreduce.cu -lnccl -lcudart -o nccl_mpi_allreduce
// Launch: mpirun -np <N> ./nccl_mpi_allreduce
#include <mpi.h>
#include <nccl.h>
#include <cuda_runtime.h>
#include <stdio.h>
#include <stdlib.h>

#define MPICHECK(cmd) do {                                     \
    int e = cmd;                                               \
    if (e != MPI_SUCCESS) {                                    \
        fprintf(stderr, "MPI error %d at %s:%d\n", e,          \
                __FILE__, __LINE__);                           \
        MPI_Abort(MPI_COMM_WORLD, e);                          \
    }                                                          \
} while (0)

#define CUDACHECK(cmd) do {                                    \
    cudaError_t e = cmd;                                       \
    if (e != cudaSuccess) {                                    \
        fprintf(stderr, "CUDA error %s at %s:%d\n",            \
                cudaGetErrorString(e), __FILE__, __LINE__);    \
        MPI_Abort(MPI_COMM_WORLD, 1);                          \
    }                                                          \
} while (0)

#define NCCLCHECK(cmd) do {                                    \
    ncclResult_t r = cmd;                                      \
    if (r != ncclSuccess) {                                    \
        fprintf(stderr, "NCCL error %s at %s:%d\n",            \
                ncclGetErrorString(r), __FILE__, __LINE__);    \
        MPI_Abort(MPI_COMM_WORLD, 1);                          \
    }                                                          \
} while (0)

int main(int argc, char* argv[]) {
    MPICHECK(MPI_Init(&argc, &argv));

    int world_rank, world_size;
    MPICHECK(MPI_Comm_rank(MPI_COMM_WORLD, &world_rank));
    MPICHECK(MPI_Comm_size(MPI_COMM_WORLD, &world_size));

    // 1. Determine local rank using an MPI split by shared host.
    MPI_Comm local_comm;
    MPICHECK(MPI_Comm_split_type(MPI_COMM_WORLD, MPI_COMM_TYPE_SHARED,
                                 world_rank, MPI_INFO_NULL, &local_comm));
    int local_rank;
    MPICHECK(MPI_Comm_rank(local_comm, &local_rank));
    MPICHECK(MPI_Comm_free(&local_comm));

    // 2. Bind this rank to its GPU.
    int ndev = 0;
    CUDACHECK(cudaGetDeviceCount(&ndev));
    CUDACHECK(cudaSetDevice(local_rank % ndev));

    // 3. Build a NCCL unique ID on rank 0 and broadcast over MPI.
    ncclUniqueId id;
    if (world_rank == 0) NCCLCHECK(ncclGetUniqueId(&id));
    MPICHECK(MPI_Bcast(&id, sizeof(id), MPI_BYTE, 0, MPI_COMM_WORLD));

    // 4. Create a communicator for this rank.
    ncclComm_t comm;
    NCCLCHECK(ncclCommInitRank(&comm, world_size, id, world_rank));

    // 5. Allocate buffers and run an all-reduce on a dedicated stream.
    size_t count = 1 << 20;             // 1 Mi floats = 4 MiB
    float* sendbuf = nullptr;
    float* recvbuf = nullptr;
    CUDACHECK(cudaMalloc(&sendbuf, count * sizeof(float)));
    CUDACHECK(cudaMalloc(&recvbuf, count * sizeof(float)));

    cudaStream_t stream;
    CUDACHECK(cudaStreamCreate(&stream));

    NCCLCHECK(ncclAllReduce(sendbuf, recvbuf, count, ncclFloat, ncclSum,
                            comm, stream));
    CUDACHECK(cudaStreamSynchronize(stream));

    if (world_rank == 0) {
        printf("ok world=%d count=%zu\n", world_size, count);
    }

    // 6. Teardown.
    CUDACHECK(cudaFree(sendbuf));
    CUDACHECK(cudaFree(recvbuf));
    CUDACHECK(cudaStreamDestroy(stream));
    NCCLCHECK(ncclCommDestroy(comm));
    MPICHECK(MPI_Finalize());
    return 0;
}
```

### 2.3 `Makefile`

```make
NCCL_HOME ?= /usr
MPI_CXX   ?= mpicxx

nccl_mpi_allreduce: nccl_mpi_allreduce.cu
	$(MPI_CXX) -O2 -std=c++17 $< \
	    -I$(NCCL_HOME)/include -L$(NCCL_HOME)/lib \
	    -lnccl -lcudart -o $@

clean:
	rm -f nccl_mpi_allreduce
```

### 2.4 `run.sh`

```sh
#!/usr/bin/env bash
set -euo pipefail

: "${WORLD_SIZE:=8}"
: "${IFACE:=eno1}"

export NCCL_DEBUG=INFO
export NCCL_DEBUG_SUBSYS=INIT,GRAPH,NET,TUNING
export NCCL_SOCKET_IFNAME="${IFACE}"
# IB fabrics only:
# export NCCL_IB_HCA=mlx5_0,mlx5_1,mlx5_2,mlx5_3,mlx5_4,mlx5_5,mlx5_6,mlx5_7

# For Open MPI, keep MPI out of the data plane; this program only uses MPI for
# launch + bootstrap. Set TCP btl just so MPI_Bcast of the ncclUniqueId does
# not try to probe RDMA at startup; the broadcast is tiny.
export OMPI_MCA_btl=^openib,ofi
export OMPI_MCA_pml=ob1

mpirun -np "${WORLD_SIZE}" \
    --bind-to none \
    -x NCCL_DEBUG -x NCCL_DEBUG_SUBSYS -x NCCL_SOCKET_IFNAME \
    ./nccl_mpi_allreduce
```

(On SLURM, use `srun --mpi=pmix` and set the same env vars.)

### 2.5 Split-of-concerns rules the drill teaches

- The **only** MPI call on the hot path is `MPI_Bcast` of the `ncclUniqueId`
  during setup. Everything else is NCCL.
- Do not call MPI collectives on GPU buffers in the same program unless you
  are deliberately studying GPU-aware MPI — mixing is a common source of
  hangs and deadlocks when NCCL and MPI both want the same NIC resources.
- Bind the rank to its GPU **before** `ncclCommInitRank`. NCCL records the
  current device in that call.
- Treat local rank derivation as a first-class concern; `MPI_Comm_split_type
  (… MPI_COMM_TYPE_SHARED …)` is the portable way.

## 3. Validation steps

- Build: `make NCCL_HOME=/usr/local/cuda-12 MPI_CXX=mpicxx` (adjust paths).
- Smoke test on one node with 8 GPUs:
  `WORLD_SIZE=8 ./run.sh`. Expect one `ok world=8 count=1048576` line and
  `NCCL INFO` banners from every rank.
- Multi-node test (2 nodes × 8 GPUs under SLURM):
  `srun --mpi=pmix --ntasks=16 --ntasks-per-node=8 ./nccl_mpi_allreduce`.
  Expect `NCCL INFO ... nranks 16`.
- Negative tests (used in rubric):
  - Remove the `cudaSetDevice(local_rank)` line → NCCL reports
    `invalid device` or all ranks run on GPU 0 and performance collapses.
  - Replace `MPI_Bcast` of the unique ID with sending only to even ranks →
    `ncclCommInitRank` hangs waiting for peers.
  - Set `NCCL_DEBUG=INFO` and confirm the algorithm/protocol lines match
    exercise-01's expected pattern for your fabric.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|---|---|---|
| MPI used only for launch + unique-ID bootstrap | 20% | Explicit in the design; no MPI calls on the hot path. |
| Local-rank-to-GPU binding is correct and documented | 15% | `MPI_Comm_split_type(…SHARED…)` + `cudaSetDevice`. |
| Error checking on every MPI/CUDA/NCCL call | 10% | `MPICHECK`/`CUDACHECK`/`NCCLCHECK` macros present. |
| Build + launch artefacts provided | 15% | Makefile + run.sh + usable env vars. |
| Negative tests documented | 10% | Three deliberate failure modes. |
| Data-plane choice (NCCL) justified against GPU-aware MPI | 10% | Written rationale; no claim that one is universally faster without measurement. |
| References official NCCL + MPI docs | 10% | Links present. |
| Flags thread-mode / stream-ownership caveats | 10% | `MPI_THREAD_MULTIPLE` discussed. |

## 5. Common mistakes

- Forgetting `cudaSetDevice` before `ncclCommInitRank` — NCCL captures the
  active device at that moment.
- Using the global MPI rank as the CUDA device id on multi-node runs
  (e.g., rank 12 → device 12 on a host with 8 GPUs → error).
- Trying to broadcast the `ncclUniqueId` with `MPI_Bcast` using `MPI_CHAR`
  without `sizeof(ncclUniqueId)` — the id is a POD struct, use `MPI_BYTE`
  with the correct byte count.
- Running MPI collectives on device-side buffers alongside NCCL collectives
  without a plan — both can contend for the same RDMA resources and
  deadlock.
- Not isolating MPI from the data-plane fabric. If MPI is also used for
  heavy exchange, the chosen MPI transport (UCX/OFI) competes with NCCL
  for NIC resources; measure before enabling.
- Requesting `MPI_THREAD_MULTIPLE` unnecessarily — some MPI builds slow down
  under that mode.

## 6. References

- NVIDIA NCCL User Guide — Examples (NCCL + MPI unique-ID bootstrap):
  https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/examples.html
- NVIDIA NCCL API — `ncclCommInitRank`, `ncclGetUniqueId`:
  https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/api/comms.html
- MPI Forum — MPI-4.1 standard (section on `MPI_Comm_split_type`,
  `MPI_Bcast`, thread modes):
  https://www.mpi-forum.org/docs/
- Open MPI documentation (mpirun, btl/pml selection, PMIx):
  https://docs.open-mpi.org/
- NVIDIA CUDA Runtime API (`cudaSetDevice`, streams):
  https://docs.nvidia.com/cuda/cuda-runtime-api/
- SLURM `srun --mpi` / PMIx reference:
  https://slurm.schedmd.com/mpi_guide.html
