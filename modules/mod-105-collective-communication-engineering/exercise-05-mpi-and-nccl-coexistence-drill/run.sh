#!/usr/bin/env bash
set -euo pipefail

: "${WORLD_SIZE:=8}"
: "${IFACE:=eno1}"

export NCCL_DEBUG=INFO
export NCCL_DEBUG_SUBSYS=INIT,GRAPH,NET,TUNING
export NCCL_SOCKET_IFNAME="${IFACE}"
# IB fabrics: pin the HCA list to match your rail map.
# export NCCL_IB_HCA=mlx5_0,mlx5_1,mlx5_2,mlx5_3,mlx5_4,mlx5_5,mlx5_6,mlx5_7

# Keep MPI off the data plane. This program only uses MPI for launch and the
# unique-id broadcast; forcing ob1/tcp avoids RDMA probing during startup.
export OMPI_MCA_btl=^openib,ofi
export OMPI_MCA_pml=ob1

mpirun -np "${WORLD_SIZE}" \
    --bind-to none \
    -x NCCL_DEBUG -x NCCL_DEBUG_SUBSYS -x NCCL_SOCKET_IFNAME \
    ./nccl_mpi_allreduce
