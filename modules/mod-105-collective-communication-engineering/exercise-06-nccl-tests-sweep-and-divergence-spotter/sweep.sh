#!/usr/bin/env bash
# Run a standard nccl-tests sweep and write one JSON file per op.
# Usage: ./sweep.sh <out_dir> <np> [extra mpirun args...]
#
# Env (override as needed):
#   NCCL_TESTS_HOME   path to built nccl-tests binaries (default: /opt/nccl-tests)
#   HOSTFILE          mpirun hostfile for multi-node runs
#   GPUS_PER_NODE     passed to nccl-tests via -g (default: 8)
#   MIN_BYTES / MAX_BYTES / STEP_FACTOR  sweep range (default: 8 / 4G / 2)
set -euo pipefail

OUT_DIR="${1:?out_dir required}"
NP="${2:?np required}"
shift 2

NCCL_TESTS_HOME="${NCCL_TESTS_HOME:-/opt/nccl-tests}"
GPUS_PER_NODE="${GPUS_PER_NODE:-8}"
MIN_BYTES="${MIN_BYTES:-8}"
MAX_BYTES="${MAX_BYTES:-4G}"
STEP_FACTOR="${STEP_FACTOR:-2}"

mkdir -p "${OUT_DIR}"

export NCCL_DEBUG=WARN

OPS=(all_reduce all_gather reduce_scatter broadcast alltoall)

for op in "${OPS[@]}"; do
    bin="${NCCL_TESTS_HOME}/build/${op}_perf"
    if [[ ! -x "${bin}" ]]; then
        echo "skip ${op}: ${bin} not found" >&2
        continue
    fi
    echo "=== ${op} ==="
    mpirun -np "${NP}" \
           ${HOSTFILE:+--hostfile "${HOSTFILE}"} \
           "$@" \
           "${bin}" -b "${MIN_BYTES}" -e "${MAX_BYTES}" \
                    -f "${STEP_FACTOR}" -g "${GPUS_PER_NODE}" \
           | tee "${OUT_DIR}/${op}.txt" \
           | python3 "$(dirname "$0")/parse_nccl_tests.py" --op "${op}" \
           > "${OUT_DIR}/${op}.json"
done

echo "wrote JSON sweeps to ${OUT_DIR}"
