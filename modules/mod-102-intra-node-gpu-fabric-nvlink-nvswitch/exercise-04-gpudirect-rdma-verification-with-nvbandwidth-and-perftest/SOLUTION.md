# exercise-04 — GPUDirect RDMA Verification with `nvbandwidth` and `perftest` — Solution

## 1. Solution overview

This is a **hands-on implementation** exercise. The learner must:

1. Confirm the system has GPUDirect RDMA (GDR) correctly enabled — i.e. an
   RDMA-capable NIC and a CUDA-aware kernel driver.
2. Measure intra-node bandwidth with NVIDIA's `nvbandwidth` tool.
3. Measure inter-node RDMA bandwidth with GPU buffers using the
   CUDA-enabled builds of `perftest` (`ib_write_bw --use_cuda`,
   `ib_read_bw --use_cuda`).
4. Diff the measured numbers against the theoretical PCIe + NIC budget and
   flag where the real world is falling short of theory.

The output artefact is a reproducible test script, a filled-in results
table, and a short "fault tree" for common mis-readings.

## 2. Worked implementation

### 2.1 Preflight checklist

Before you can trust any GDR number, confirm the stack:

```bash
# 1. GPU driver is loaded and sees the GPUs
nvidia-smi

# 2. NIC driver is loaded and MLX5 devices present (Mellanox / NVIDIA NICs)
ibv_devinfo

# 3. GPUDirect RDMA kernel module is loaded. On recent drivers this is
#    built into nvidia.ko (nvidia_peermem replaces the older nv_peer_mem).
lsmod | grep -E 'nvidia_peermem|nv_peer_mem'

# 4. Confirm NIC and GPU share a root complex (rail alignment)
nvidia-smi topo -m

# 5. Confirm PCIe link status on both GPU and NIC (expect Gen5 x16 on
#    current hardware)
sudo lspci -vv -s $(lspci | awk '/NVIDIA Corporation/{print $1; exit}') \
    | grep LnkSta
sudo lspci -vv -s $(lspci | awk '/Mellanox|ConnectX/{print $1; exit}') \
    | grep LnkSta
```

Expected signals:

- `nvidia_peermem` present on recent drivers (or `nv_peer_mem` on older ones).
- `nvidia-smi topo -m` shows the chosen GPU and the chosen NIC as `PIX`
  or `PXB` (same PCIe switch / same root port), not `SYS` (crossing the
  CPU interconnect). `SYS` placement produces a large, silent GDR
  penalty.
- `LnkSta` for both GPU and NIC shows the expected speed/width
  (e.g. `32GT/s`, `x16` on Gen5 systems). A downshift here is the
  first thing to fix; no benchmark run matters until this is clean.

### 2.2 Intra-node bandwidth with `nvbandwidth`

NVIDIA's `nvbandwidth`
(<https://github.com/NVIDIA/nvbandwidth>) is the modern replacement for the
old `p2pBandwidthLatencyTest` CUDA sample. It measures:

- Host-to-device and device-to-host memcpy (PCIe path).
- Device-to-device memcpy between every GPU pair (NVLink / PCIe).
- Latency variants.

A minimal run pattern:

```bash
# Install (as root or in a container with CUDA toolkit present).
git clone https://github.com/NVIDIA/nvbandwidth.git
cd nvbandwidth
cmake -S . -B build && cmake --build build -j

# List available tests
./build/nvbandwidth --list

# Run the standard set and emit JSON
./build/nvbandwidth \
  --testsamples 3 \
  --json results-$(hostname).json

# Targeted tests for GDR capacity planning
./build/nvbandwidth --test host_to_device_memcpy_ce
./build/nvbandwidth --test device_to_host_memcpy_ce
./build/nvbandwidth --test device_to_device_memcpy_read_ce
./build/nvbandwidth --test device_to_device_memcpy_write_ce
```

Expected ranges for a healthy Gen5 / NVLink 4 (H100) node:

| Test | Expected (per direction) | Signal if lower |
|---|---|---|
| `host_to_device_memcpy_ce` | ~55–60 GB/s per GPU | PCIe link downshift, retimer fault, cross-socket placement |
| `device_to_host_memcpy_ce` | ~55–60 GB/s per GPU | Same |
| `device_to_device_memcpy_*_ce` (NVLink-reachable pair) | Close to NVLink theoretical (hundreds of GB/s; exact value depends on the GPU generation — see mod-102 exercise-01) | Fabric Manager issue, NVLink lane drop |

### 2.3 Inter-node GDR with `perftest`

`perftest` (<https://github.com/linux-rdma/perftest>) ships `ib_write_bw`,
`ib_read_bw`, `ib_send_bw`, and `ib_write_lat`. When built against CUDA,
these take a `--use_cuda=<gpu_id>` flag that allocates the buffer in GPU
memory and exercises true GDR. On recent releases the flag is
`--use_cuda=N`; on some distro-packaged builds it is `--use-cuda` or
requires rebuilding against the local CUDA. Always verify with
`--help`.

Build pattern (on each node):

```bash
sudo apt-get install -y rdma-core libibverbs-dev
git clone https://github.com/linux-rdma/perftest.git
cd perftest
./autogen.sh
./configure --with-cuda=/usr/local/cuda \
            CPPFLAGS="-I/usr/local/cuda/include" \
            LDFLAGS="-L/usr/local/cuda/lib64 -lcudart"
make -j
```

On the **server** node:

```bash
# Pin to the NIC and GPU that are rail-aligned
export CUDA_VISIBLE_DEVICES=0
numactl --cpunodebind=0 --membind=0 \
  ./ib_write_bw \
    -d mlx5_0 \
    --use_cuda=0 \
    --report_gbits \
    -s 1048576 \
    -D 15
```

On the **client** node (same pattern, pointing to the server's IP /
hostname at the end of the command):

```bash
export CUDA_VISIBLE_DEVICES=0
numactl --cpunodebind=0 --membind=0 \
  ./ib_write_bw \
    -d mlx5_0 \
    --use_cuda=0 \
    --report_gbits \
    -s 1048576 \
    -D 15 \
    <server-hostname-or-ip>
```

A clean run should hit, per direction:

- **Within ~95% of NIC line rate** on a 400 Gb/s NDR / 400 GbE NIC on
  Gen5 x16, i.e. ~360–380 Gb/s.
- Latency with `ib_write_lat` low enough to be NIC-dominated, not
  software-dominated.

Add equivalent `ib_read_bw` and `ib_send_bw` runs for completeness —
`write_bw` is often the fastest, `read_bw` is the most sensitive to
NIC configuration and PFC settings.

### 2.4 Diffing against theory

The point of this exercise is not just "big number good" — it is to
*diff* the measured number against the theoretical budget.

Theoretical GDR cap (per direction, per GPU):

```
min( PCIe(GPU,NIC)_bw , NIC_line_rate )
```

Example (H100 PCIe x16 Gen5, 400 Gb/s NIC on x16 Gen5):

- PCIe x16 Gen5 usable ≈ 63 GB/s = 504 Gb/s
- NIC line rate = 400 Gb/s
- Ceiling = 400 Gb/s

If `ib_write_bw --use_cuda` measures 380 Gb/s, you are within 5% of
ceiling — normal.

If it measures 200 Gb/s, start a fault tree:

1. Is `nvidia_peermem` loaded? If not, you are *not* doing GDR;
   you are doing a host-bounce copy.
2. Is the NIC on the same root complex as the GPU? Check
   `nvidia-smi topo -m`. `SYS` placement cuts bandwidth
   dramatically and is silent.
3. Is the PCIe link at the expected speed/width? `lspci -vv | grep
   LnkSta`.
4. Is `numactl` pinning CPU to the NUMA node of the NIC? NUMA
   mismatches cost real throughput.
5. Is PFC / ECN configured consistently end-to-end on the fabric?
   Mis-configured flow control on RoCEv2 silently throttles.
6. Firmware: NIC firmware mismatches between server/client have
   been a repeat offender; `mstflint` to check.

### 2.5 Deliverable: test harness script

Suggested reference script that the learner commits as
`gdr-smoke.sh` alongside their solution:

```bash
#!/usr/bin/env bash
set -euo pipefail

GPU_ID=${GPU_ID:-0}
IB_DEV=${IB_DEV:-mlx5_0}
NUMA=${NUMA:-0}
REMOTE=${REMOTE:-}

echo "=== 1. Preflight ==="
nvidia-smi -L
ibv_devinfo -d "${IB_DEV}" | head -n 20
lsmod | grep -E 'nvidia_peermem|nv_peer_mem' || {
  echo "ERROR: GPUDirect RDMA kernel module not loaded" >&2
  exit 1
}

echo "=== 2. Topology ==="
nvidia-smi topo -m

echo "=== 3. Intra-node bandwidth ==="
nvbandwidth --test host_to_device_memcpy_ce \
            --test device_to_host_memcpy_ce \
            --test device_to_device_memcpy_write_ce

echo "=== 4. Inter-node GDR (${REMOTE:+client mode -> $REMOTE}${REMOTE:-server mode}) ==="
if [[ -z "${REMOTE}" ]]; then
  numactl --cpunodebind="${NUMA}" --membind="${NUMA}" \
    ib_write_bw -d "${IB_DEV}" --use_cuda="${GPU_ID}" \
                --report_gbits -s 1048576 -D 15
else
  numactl --cpunodebind="${NUMA}" --membind="${NUMA}" \
    ib_write_bw -d "${IB_DEV}" --use_cuda="${GPU_ID}" \
                --report_gbits -s 1048576 -D 15 "${REMOTE}"
fi
```

## 3. Validation steps

1. Run the preflight checklist (§2.1). Every check must pass before
   you proceed; a failed preflight invalidates the benchmark.
2. `nvbandwidth` host↔device numbers should sit at ~90–95% of the
   theoretical PCIe x16 at the installed Gen (see exercise-03 table).
3. `nvbandwidth` device↔device numbers for NVLink-reachable pairs
   should match the per-pair NVLink bandwidth within ~5%.
4. `ib_write_bw --use_cuda` should sit at ≥90% of NIC line rate on a
   clean fabric.
5. Rail alignment: repeat the `ib_write_bw --use_cuda` run with
   deliberately *wrong* NIC/GPU pairing (`CUDA_VISIBLE_DEVICES` and
   `-d mlx5_*` chosen to cross sockets). The learner should
   demonstrate the resulting regression and relate it back to
   `nvidia-smi topo -m`.
6. Capture all results in a table alongside expected ranges so the
   grader can see diffs, not just absolute numbers.

## 4. Rubric / review checklist

| # | Criterion | Weight |
|---|---|---|
| R1 | Preflight checks: `nvidia-smi`, `ibv_devinfo`, `nvidia_peermem`, `nvidia-smi topo -m`, `lspci` LnkSta | 15% |
| R2 | Correct `nvbandwidth` invocations for H2D, D2H, D2D | 15% |
| R3 | Correct `perftest` build against CUDA; `--use_cuda` flag used; `numactl` pin to NIC NUMA | 20% |
| R4 | Theoretical ceiling computed as `min(PCIe, NIC_rate)` and compared against measured | 15% |
| R5 | Fault tree with at least five actionable checks (peermem, rail alignment, Lnk downshift, NUMA, PFC/ECN, firmware) | 15% |
| R6 | Reproducible script committed with the solution | 10% |
| R7 | Results table with expected vs. measured | 10% |

Pass threshold: 75%.

## 5. Common mistakes

- **Running `perftest` without `--use_cuda`.** You end up measuring
  host-memory RDMA, which hides the GDR path entirely. Always verify
  via `ib_write_bw --help` that CUDA support is compiled in.
- **Using the old `nv_peer_mem` module on a driver that ships
  `nvidia_peermem`** (or vice-versa). Only one is active at a time;
  a mismatch produces a GDR silently-off box.
- **Cross-socket NIC/GPU pairing.** `nvidia-smi topo -m` reading
  `SYS` between the chosen GPU and NIC is the single most common
  cause of "GDR works but slow".
- **Omitting `numactl`.** Without CPU pinning to the NIC's NUMA
  node, kernel buffers can land on the wrong socket, and large
  messages spend time traversing the CPU interconnect.
- **Comparing against NVLink numbers for an inter-node test.** The
  ceiling inter-node is the **NIC**, not NVLink; NVLink does not
  cross the chassis.
- **Running `perftest` without `-D` (duration) or at too small `-s`
  (message size).** Short runs are dominated by setup overhead and
  produce misleading numbers.
- **Trusting one-off numbers without PFC/ECN sanity.** A RoCEv2
  fabric with mis-aligned PFC can look fine on a 15-second run and
  collapse under real collectives. Note the bench is not a
  substitute for a congestion test.

## 6. References

- NVIDIA GPUDirect RDMA documentation —
  <https://docs.nvidia.com/cuda/gpudirect-rdma/>
- NVIDIA `nvbandwidth` repository —
  <https://github.com/NVIDIA/nvbandwidth>
- `perftest` (Linux RDMA) —
  <https://github.com/linux-rdma/perftest>
- NVIDIA / Mellanox `nvidia_peermem` module notes —
  <https://docs.nvidia.com/networking/display/mlnxofedv/>
- NVIDIA DOCA / OFED documentation —
  <https://docs.nvidia.com/networking/>
- Linux RDMA subsystem documentation —
  <https://www.kernel.org/doc/html/latest/driver-api/infiniband.html>
- OWASP ML Security Top 10 — <https://owasp.org/www-project-machine-learning-security-top-10/>
- MITRE ATLAS — <https://atlas.mitre.org/>
- NIST AI Risk Management Framework — <https://www.nist.gov/itl/ai-risk-management-framework>
