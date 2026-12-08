# exercise-01: GPUDirect Storage Verification and Measurement — Solution

## 1. Solution overview

GPUDirect Storage (GDS) lets an NVMe or RDMA storage target DMA directly
into GPU memory using the `cuFile` API, bypassing the CPU bounce buffer
that the default POSIX path takes. The learner's job is to confirm that
GDS is actually engaging end-to-end on a given host and then quantify the
benefit against the non-GDS path.

This solution walks a worked configuration audit on a reference node and a
measurement procedure that produces a defensible bandwidth and
CPU-utilization comparison. It is agnostic to whether the target is a
local NVMe namespace, a GDS-enabled parallel filesystem (GPFS, Lustre with
the GDS plugin, WekaFS, VAST, DDN EXAScaler, etc.), or an NFS-over-RDMA
mount advertising cuFile support.

Scope boundaries for the exercise:

- It does *not* tune the training I/O stack; it only measures a
  storage-to-GPU path in isolation.
- It treats the fabric as fixed: the learner does not reconfigure RDMA
  QoS or NIC rails here, only observes them.

## 2. Implementation

### 2.1 Pre-flight: establish the host is GDS-capable

Run as the user that owns the target buffer path (not necessarily root
for the benchmark, but root for the probe):

```bash
# 1. nvidia-fs kernel driver is loaded.
lsmod | grep nvidia_fs

# 2. GDS userspace + config are installed.
dpkg -l | grep -E 'nvidia-fs|cuda|gds-tools' \
  || rpm -qa | grep -E 'nvidia-fs|cuda|gds-tools'

# 3. Primary diagnostic: gdscheck.
/usr/local/cuda/gds/tools/gdscheck.py -p
```

`gdscheck.py -p` produces a platform report. The learner must confirm
every one of the following lines in the output:

- `GDS release version: <version>` present and non-empty.
- `nvidia_fs version:   <version>` present and non-empty.
- `IOMMU: disabled` **or** `IOMMU: passthrough`. GDS does not support a
  translating IOMMU with GPU BAR1 mappings; this is the single most common
  blocking misconfiguration.
- `Platform support` lists the deployed storage class (e.g., `NVMe`,
  `RDMA`, `NFS`) as `Supported`.
- `WekaFS /.../`, `LustreFS /...`, `GPFS /...`, `NFS /...`, or `NVMe /...`
  mount under the "Supported GDS IO types" block corresponding to the
  target.

If any of the above is missing, fix the config before running the
benchmark; a benchmark that silently falls back to the compatibility path
will look like a working GDS result but is not one.

### 2.2 Confirm the data path is actually DMA'ing to GPU memory

Even with the driver loaded, a particular file open can still use the
compatibility (CPU-bounce) path if any of (a) O_DIRECT fails, (b) the
alignment is wrong, or (c) the mount is not in the GDS allowlist.

The ground-truth signal is `/proc/driver/nvidia-fs/stats`:

```bash
cat /proc/driver/nvidia-fs/stats | sed -n '1,40p'
```

Identify the `Reads` and `Writes` counter rows. Record the `OK` and
`BOUNCE_BUFFER` (also called `Err`/`CPU fallback` depending on driver
version) counters *before* and *after* the benchmark. The ratio
`BOUNCE_BUFFER / (OK + BOUNCE_BUFFER)` must be at or near zero for a
clean GDS run. A non-trivial bounce-buffer count means the benchmark is
mixing paths and its throughput cannot be attributed to GDS.

Per-file verification: run a single-process `gdsio` job (below) with
`-V` (verbose). The log line reports `cuFile Lib version` and the
selected transfer mode; it must not say "POSIX fallback".

### 2.3 Measurement: paired GDS vs. non-GDS run

NVIDIA ships `gdsio` as the canonical benchmark. Use a *paired* design:
identical payload, identical queue depth, identical block size, only the
I/O path differs.

```bash
# Common parameters.
DIR=/mnt/gds/bench            # path on the GDS-enabled mount
SIZE=16G                      # per-worker file size
BS=1M                         # block size
QD=16                         # queue depth per worker
WORKERS=8                     # concurrent worker threads
DURATION=60                   # seconds

# Baseline: CPU bounce path (cuFile disabled for this handle).
# gdsio flag "-x 1" selects CPU path on recent gds-tools; verify with -h.
/usr/local/cuda/gds/tools/gdsio \
  -D $DIR -d 0 -w $WORKERS -s $SIZE -i $BS -I 1 -x 1 -T $DURATION

# GDS path.
/usr/local/cuda/gds/tools/gdsio \
  -D $DIR -d 0 -w $WORKERS -s $SIZE -i $BS -I 1 -x 0 -T $DURATION
```

Record for each run:

| Signal | Source |
| --- | --- |
| Throughput (GiB/s read, GiB/s write) | `gdsio` summary line |
| p50 / p99 latency per 1 MiB op | `gdsio` histogram |
| CPU utilization (user + sys) | `mpstat -P ALL 1 $DURATION` |
| GPU PCIe RX bandwidth | `nvidia-smi dmon -s t -c $DURATION` |
| `nvidia-fs` OK vs BOUNCE_BUFFER delta | `/proc/driver/nvidia-fs/stats` |
| NIC RDMA counters (if RDMA target) | `ethtool -S` or `mlnx_perf` |

Expected shape of a passing result on a well-configured node, for a
large sequential 1 MiB read workload:

- GDS throughput ≥ baseline throughput (never lower by more than
  measurement noise).
- CPU utilization for the GDS run is a small fraction of the baseline,
  because the memcpy bounce is gone.
- GPU PCIe RX during the GDS run matches `gdsio` throughput; during the
  baseline run it is split with host-memory copy traffic.
- `nvidia-fs` OK counter advances; `BOUNCE_BUFFER` counter does not.

Specific speedup *ratios* are workload- and hardware-dependent; do not
publish a single expected multiplier.

### 2.4 Guard-rails before reporting results

- Repeat each run at least three times and report the median with
  min/max; the first run on a cold cache is always an outlier.
- Clear caches between runs if the mount honours it (local NVMe:
  `echo 3 > /proc/sys/vm/drop_caches`; parallel FS: vendor-specific).
- Fix one variable at a time. If the plan is to compare block sizes,
  keep queue depth and worker count identical across runs.

## 3. Validation steps

A learner submission is considered valid if an evaluator can reproduce
all of:

1. `gdscheck.py -p` output attached, with no `Not Supported`,
   `Unsupported`, or IOMMU-translating line against the deployed mount.
2. `cat /proc/driver/nvidia-fs/stats` snapshots from *before* and
   *after* each benchmark run, showing the GDS counters advancing and
   `BOUNCE_BUFFER` flat (±0 or within driver-emitted spurious ticks).
3. Two `gdsio` runs with matching parameters, one GDS and one baseline,
   each run at least three times.
4. A results table or chart that reports throughput, latency, and host
   CPU utilization for both paths.
5. A written statement identifying which GDS mount class is in use
   (`NVMe`, `RDMA`, `NFS`, `WekaFS`, `GPFS`, `LustreFS`, etc.) and which
   row of `gdscheck.py -p` was used to confirm it.

## 4. Rubric / review checklist

| # | Criterion | Weight |
| - | --- | --- |
| R1 | `gdscheck.py -p` output is attached and shows the exact mount as supported. | 15% |
| R2 | IOMMU state is explicitly reported and is `disabled` or `pt`. | 10% |
| R3 | `nvidia-fs` stats delta is presented and shows zero (or near-zero) bounce-buffer events during the GDS run. | 20% |
| R4 | Paired GDS / baseline `gdsio` runs with identical `-s/-i/-w/-I/-T` flags; parameters listed. | 15% |
| R5 | Throughput, p50, p99, CPU% reported per run, median of ≥3 trials. | 15% |
| R6 | Interpretation names the bottleneck (fabric link, NVMe queue, PCIe lane, GPU memory BW, software limit) with evidence from the counters above. | 15% |
| R7 | Caveats and sources of error are acknowledged (cache state, shared fabric load, worker pinning). | 10% |

Pass bar: ≥ 70% total *and* R1, R3 both scored.

## 5. Common mistakes

- **Reporting a speedup without the stats delta.** Throughput alone
  does not prove GDS engaged; the bounce-buffer counter must be flat.
- **Enabling GDS on an IOMMU-translating kernel.** `intel_iommu=on`
  without `iommu=pt` and without `pcie_acs_override`/IOMMU bypass will
  silently force the compatibility path.
- **Comparing against a cached baseline.** Running the baseline after the
  GDS job, with pages still in cache, makes the baseline look artificially
  fast. Always cold-cache the baseline.
- **Mixing buffer alignment.** `cuFileRead` requires block-aligned
  offsets/lengths for best results; a misaligned test devolves into the
  bounce path transparently.
- **Measuring on `/tmp` or a non-GDS mount.** `gdscheck.py` will flag
  it, but learners sometimes ignore the warning because the benchmark
  still runs.
- **Treating `nvidia-smi` GPU utilization as an I/O signal.** For a
  storage-bound test, GPU SM utilization is near zero even when the DMA
  is working; the right signal is PCIe RX in `nvidia-smi dmon -s t`.

## 6. References

- NVIDIA, *GPUDirect Storage Design Guide* — the cuFile API, driver
  model, and supported filesystem list:
  <https://docs.nvidia.com/gpudirect-storage/design-guide/index.html>
- NVIDIA, *GPUDirect Storage Troubleshooting Guide* — `gdscheck`
  interpretation and `nvidia-fs` statistics file layout:
  <https://docs.nvidia.com/gpudirect-storage/troubleshooting-guide/index.html>
- NVIDIA, *GPUDirect Storage Benchmarking and Configuration Guide* —
  `gdsio` flags and the paired-run methodology adapted above:
  <https://docs.nvidia.com/gpudirect-storage/configuration-guide/index.html>
- NVIDIA, *cuFile API Reference Guide*:
  <https://docs.nvidia.com/gpudirect-storage/api-reference-guide/index.html>
- NVIDIA, *GPUDirect Storage O_DIRECT / alignment requirements*
  (section of the Design Guide).
- Linux kernel documentation, `Documentation/admin-guide/kernel-parameters.txt`
  — `intel_iommu`, `iommu=pt` semantics.

<!-- Source-policy note: this exercise sits in the storage-fabric domain,
so the role-level approved sources (OWASP ML Top 10, MITRE ATLAS, NIST
AI RMF) do not substantively apply. Official vendor and kernel
documentation above are the primary standards for this topic. -->
