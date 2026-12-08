# exercise-02 — NCCL Env-Var Tuning Cookbook · Reference Solution

## 1. Solution overview

NCCL exposes dozens of environment variables; most jobs should touch fewer than
ten. This cookbook groups them by *job* (debug a hang, pin to the right NIC,
disable a broken transport, tune for small-message latency, tune for large
bandwidth, enable SHARP), gives a safe default recipe per fabric class, and
makes clear which knobs are *diagnostic-only* vs. acceptable in production.

The authoritative list is the NCCL user guide's "Environment Variables" page —
this cookbook is a filter on it, not a replacement.

## 2. Implementation

### 2.1 Baseline: variables every multi-node job should set explicitly

| Variable | What it controls | Why set it explicitly |
|---|---|---|
| `NCCL_DEBUG` | Log verbosity (`VERSION`, `WARN`, `INFO`, `TRACE`) | Pin to `WARN` in prod, `INFO` during bring-up so the chosen algo/proto/topology is captured. |
| `NCCL_DEBUG_SUBSYS` | Which subsystems log | Scope `INFO` to `INIT,GRAPH,NET,TUNING` instead of everything. |
| `NCCL_SOCKET_IFNAME` | Interface(s) for the OOB bootstrap and TCP fallback | Prevents accidental bootstrap over the management NIC. |
| `NCCL_IB_HCA` | Which IB/RoCE HCAs to use, and in what order | Removes the loopback/mlx5_0-only ambiguity on multi-HCA hosts. |
| `NCCL_IB_GID_INDEX` | RoCE GID selection (v1 vs v2) | On RoCEv2 fabrics, pin to the v2 GID index that matches the tenant's VLAN/PFC config. |
| `NCCL_ASYNC_ERROR_HANDLING` (framework-level, PyTorch) | Convert NCCL errors into exceptions | So a single-rank fault surfaces instead of hanging the job. |

### 2.2 Transport selection

| Variable | Default | When to change |
|---|---|---|
| `NCCL_P2P_DISABLE` | `0` | Set `1` only to prove a P2P (NVLink/PCIe) hardware issue; never in prod. |
| `NCCL_P2P_LEVEL` | auto | Rarely needed; use when a buggy BIOS/PCIe switch forces NCCL to pick a slower path. |
| `NCCL_SHM_DISABLE` | `0` | Set `1` if `/dev/shm` is misconfigured (containers without a tmpfs). Fix the mount instead. |
| `NCCL_NET_GDR_LEVEL` | auto (`PHB` on most systems) | Lower (`SYS`) only for bring-up debug; raise cautiously if GPUDirect is known-good. |
| `NCCL_IB_DISABLE` | `0` | Set `1` to force TCP for A/B isolation of fabric issues. Prod perf collapses. |
| `NCCL_NET_PLUGIN` | none | Required when using AWS EFA (`aws-ofi-nccl`), GCP TCPX, or vendor plugins. |

### 2.3 Algorithm and protocol knobs

| Variable | Values | Guidance |
|---|---|---|
| `NCCL_ALGO` | `Ring,Tree,CollNet,NVLS` (allow-list) | Leave unset. Override only with a `nccl-tests` sweep that proves a dominated region. |
| `NCCL_PROTO` | `Simple,LL,LL128` | Same discipline as `NCCL_ALGO`. |
| `NCCL_MIN_NCHANNELS` / `NCCL_MAX_NCHANNELS` | int | Tune on high-radix fabrics where NCCL under-parallelises; must be revalidated per NCCL upgrade. |
| `NCCL_NCHANNELS_PER_NET_PEER` | int | Useful when a single NIC pair is bandwidth-bound; measure before setting. |
| `NCCL_BUFFSIZE` | bytes | Raise only if a profile shows chunking overhead. Default is usually correct. |

### 2.4 Reliability / timeout knobs (RDMA)

| Variable | Default | Guidance |
|---|---|---|
| `NCCL_IB_TIMEOUT` | 20 (0.5 s per retry step; log₂ encoding) | Raise to 22–23 on large, lossy RoCEv2 fabrics where PFC pauses can stretch RTT. |
| `NCCL_IB_RETRY_CNT` | 7 | Raise to 12 for transient-drop tolerance; keep an alert if hits are frequent. |
| `NCCL_IB_AR_THRESHOLD` | 8192 | Vendor-tunable; leave alone unless the IB stack guidance says otherwise. |
| `NCCL_IB_PCI_RELAXED_ORDERING` | auto | Only toggle under NVIDIA/vendor direction; can mask memory-ordering bugs. |

### 2.5 SHARP / CollNet knobs

| Variable | Guidance |
|---|---|
| `NCCL_COLLNET_ENABLE` | Set `1` to opt in to CollNet. Required alongside a working `sharp_daemon`/`sharp_am`. |
| `NCCL_ALGO=CollNet,...` | Keep CollNet in the allow-list; do not pin to CollNet only, or jobs fall over when a tree isn't available. |
| `SHARP_COLL_LOG_LEVEL` / `SHARP_COLL_ENABLE_SAT` | SHARP-side knobs (not NCCL) that gate aggregation-tree usage. |

### 2.6 Topology / graph persistence

| Variable | Guidance |
|---|---|
| `NCCL_TOPO_DUMP_FILE` | During bring-up, dump the topology NCCL inferred. Commit the file after review. |
| `NCCL_TOPO_FILE` | In production, point at the reviewed topo XML to avoid re-discovery on every job start. |
| `NCCL_GRAPH_DUMP_FILE` / `NCCL_GRAPH_FILE` | Same idea for the ring/tree graph NCCL chose. |

### 2.7 Three ready-to-paste recipes

**A — Single DGX/HGX 8×H100 node (no IB):**
```
NCCL_DEBUG=INFO
NCCL_DEBUG_SUBSYS=INIT,GRAPH,TUNING
NCCL_P2P_DISABLE=0
NCCL_SHM_DISABLE=0
```

**B — Multi-node InfiniBand NDR with SHARP:**
```
NCCL_DEBUG=INFO
NCCL_DEBUG_SUBSYS=INIT,GRAPH,NET,TUNING
NCCL_SOCKET_IFNAME=eno1          # OOB only
NCCL_IB_HCA=mlx5_0,mlx5_1,mlx5_2,mlx5_3,mlx5_4,mlx5_5,mlx5_6,mlx5_7
NCCL_IB_TIMEOUT=22
NCCL_IB_RETRY_CNT=12
NCCL_COLLNET_ENABLE=1
NCCL_TOPO_FILE=/etc/nvidia/nccl-topo.xml
```

**C — Multi-node 400G RoCEv2, no SHARP:**
```
NCCL_DEBUG=INFO
NCCL_DEBUG_SUBSYS=INIT,GRAPH,NET,TUNING
NCCL_SOCKET_IFNAME=eno1
NCCL_IB_HCA=mlx5_0,mlx5_1,mlx5_2,mlx5_3,mlx5_4,mlx5_5,mlx5_6,mlx5_7
NCCL_IB_GID_INDEX=3              # verify with show_gids per fabric
NCCL_IB_TIMEOUT=22
NCCL_IB_RETRY_CNT=12
NCCL_NET_GDR_LEVEL=PHB
```

(Values are illustrative defaults; `NCCL_IB_GID_INDEX` and `NCCL_IB_HCA` must be
verified per host — see validation steps.)

### 2.8 Variables that are diagnostic only (do not ship to prod)

- `NCCL_DEBUG=TRACE` — enormous log volume.
- `NCCL_P2P_DISABLE=1`, `NCCL_SHM_DISABLE=1`, `NCCL_IB_DISABLE=1` — all three
  force slower paths and only exist to isolate hardware bugs.
- `NCCL_NET_GDR_LEVEL=SYS` — disables GPUDirect RDMA.
- Any `NCCL_ALGO`/`NCCL_PROTO` pin without a measurement committed alongside.

## 3. Validation steps

1. Dump defaults: run the training entrypoint with `NCCL_DEBUG=INFO` and
   capture the "NCCL INFO" banner that lists chosen algo/proto/channels.
2. Verify HCA list with `ibv_devinfo` (or `rdma link show` for RoCE) and
   cross-check `NCCL_IB_HCA`.
3. Verify GID with `show_gids` (Mellanox) on each host and pin the index that
   matches the correct v2 GID on the right VLAN.
4. Run `nccl-tests` `all_reduce_perf -b 8 -e 4G -f 2 -g <gpu/node>` with and
   without each candidate knob; keep only knobs that move the sweep in the
   right direction by a measurable margin.
5. Enable `NCCL_TOPO_DUMP_FILE`, inspect the XML, commit it, then set
   `NCCL_TOPO_FILE` to that path. Startup time drops and tuner choices become
   stable across hosts.
6. For SHARP: confirm `sharp_hello` succeeds on all nodes, then enable
   `NCCL_COLLNET_ENABLE=1` and look for `CollNet` lines in the NCCL INFO
   output under `NCCL_DEBUG_SUBSYS=TUNING`.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|---|---|---|
| Groups variables by purpose (not alphabetic) | 10% | Transport / algo / timeout / SHARP / topology sections present. |
| Separates diagnostic-only from production knobs | 15% | Explicit list. |
| Provides per-fabric recipes with values you can defend | 25% | A/B/C recipes present and values justified. |
| Ties each override to a validation step | 20% | nccl-tests or `ibv_devinfo`/`show_gids` mentioned. |
| Avoids cargo-culting `NCCL_ALGO`/`NCCL_PROTO` | 10% | Both left unset by default, overrides gated on measurement. |
| References the official env-var page | 10% | Explicit link. |
| Mentions version/driver sensitivity | 10% | Reader is warned to re-validate on upgrade. |

## 5. Common mistakes

- Setting `NCCL_IB_HCA=mlx5_0` on an 8-NIC rail-optimized system — pins all
  traffic to one rail.
- Using `NCCL_SOCKET_IFNAME` to try to force *data* traffic onto a specific
  Ethernet port; it is an OOB-bootstrap/TCP-fallback knob, not a data-plane
  selector.
- Leaving `NCCL_DEBUG=TRACE` on in production — fills stderr, hides real
  warnings, and slows the job measurably.
- Pinning `NCCL_ALGO=Ring` "for determinism"; NCCL's determinism levers are
  `NCCL_ALGO=Tree` for small-N determinism concerns *plus* framework-level
  deterministic flags, not an algorithm pin.
- Copy-pasting a tuned env block from a different cluster. Values depend on
  the fabric, the GID layout, and the NIC rail map.
- Forgetting to persist `NCCL_TOPO_FILE`; every job start re-walks sysfs and
  tuner choices can drift between hosts.

## 6. References

- NVIDIA NCCL User Guide — Environment Variables (authoritative list):
  https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html
- NVIDIA NCCL User Guide — Troubleshooting:
  https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/troubleshooting.html
- NVIDIA NCCL User Guide — Using NCCL (networking, transports, topology):
  https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/usage/communicators.html
- NVIDIA SHARP (CollNet backend) documentation:
  https://docs.nvidia.com/networking/display/sharpv300
- Mellanox/NVIDIA RoCE configuration reference (for `NCCL_IB_GID_INDEX`
  selection via `show_gids`):
  https://enterprise-support.nvidia.com/s/article/howto-configure-roce-on-connectx-4
- `nccl-tests` repository (sweep harness used for validation):
  https://github.com/NVIDIA/nccl-tests
