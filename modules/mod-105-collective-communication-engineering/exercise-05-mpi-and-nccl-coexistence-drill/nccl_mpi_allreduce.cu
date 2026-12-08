// Minimal NCCL + MPI coexistence example.
//
// Build:  mpicxx -O2 -std=c++17 nccl_mpi_allreduce.cu -lnccl -lcudart -o nccl_mpi_allreduce
// Launch: mpirun -np <N> ./nccl_mpi_allreduce
//
// Design (see SOLUTION.md for rationale):
//   MPI handles launch + broadcast of the NCCL unique id.
//   NCCL owns the GPU data plane. Every rank binds to its local GPU before
//   ncclCommInitRank. All calls are error-checked.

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

    MPI_Comm local_comm;
    MPICHECK(MPI_Comm_split_type(MPI_COMM_WORLD, MPI_COMM_TYPE_SHARED,
                                 world_rank, MPI_INFO_NULL, &local_comm));
    int local_rank;
    MPICHECK(MPI_Comm_rank(local_comm, &local_rank));
    MPICHECK(MPI_Comm_free(&local_comm));

    int ndev = 0;
    CUDACHECK(cudaGetDeviceCount(&ndev));
    if (ndev <= 0) {
        fprintf(stderr, "rank %d: no CUDA device\n", world_rank);
        MPI_Abort(MPI_COMM_WORLD, 1);
    }
    CUDACHECK(cudaSetDevice(local_rank % ndev));

    ncclUniqueId id;
    if (world_rank == 0) NCCLCHECK(ncclGetUniqueId(&id));
    MPICHECK(MPI_Bcast(&id, sizeof(id), MPI_BYTE, 0, MPI_COMM_WORLD));

    ncclComm_t comm;
    NCCLCHECK(ncclCommInitRank(&comm, world_size, id, world_rank));

    size_t count = 1 << 20;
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

    CUDACHECK(cudaFree(sendbuf));
    CUDACHECK(cudaFree(recvbuf));
    CUDACHECK(cudaStreamDestroy(stream));
    NCCLCHECK(ncclCommDestroy(comm));
    MPICHECK(MPI_Finalize());
    return 0;
}
