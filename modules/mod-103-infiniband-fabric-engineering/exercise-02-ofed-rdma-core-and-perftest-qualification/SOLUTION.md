# mod-103 / exercise-02 — OFED / rdma-core Qualification with perftest

## 1. Solution overview

The exercise asks the learner to qualify a pair (or small set) of IB hosts
by driving the standard OFA toolchain end-to-end: install the right user-
and kernel-space stack, prove the HCA is healthy, prove the link is at the
expected width/rate, and prove unidirectional and bidirectional RDMA
bandwidth and latency meet expectations. The qualification must be
**reproducible from a checked-in script**, not a pile of ad-hoc commands.

Two stack choices are in scope and the learner must pick one and document
why:

- **Upstream `rdma-core` + distro `perftest`** — what you get on recent
  RHEL 9 / Ubuntu 22.04+ / SLES 15 SP5+. Preferred for minimal, easily
  patchable installs.
- **NVIDIA DOCA-OFED (formerly MLNX_OFED)** — vendor-supported stack with
  firmware tools (`mlxfwmanager`, `mlxlink`, `mlxconfig`) and supported
  driver versions matched to firmware.

The expected deliverable is (a) a short decision memo, (b) an idempotent
install + verify script, and (c) a test matrix with the measured numbers
and their expected ranges.

## 2. Worked answer / Implementation

### 2.1 Decision memo (one paragraph)

Pick DOCA-OFED when the fleet runs NVIDIA ConnectX-7 / BlueField-3 or
newer and the operator wants a single supported bundle including
firmware tools, GPUDirect RDMA peer memory kernel modules, and SHARP
userspace. Pick upstream `rdma-core` when the host OS is tightly
managed (kernel updates via distro, SELinux policies, security
patching cadence) and the fabric does not need SHARP userspace or
vendor firmware tooling on the host. The memo must call out that
mixing the two (vendor userspace on upstream `rdma-core` kernel
modules) is unsupported and is a frequent cause of silent perf
regressions.

### 2.2 Install + verify script (upstream `rdma-core` path)

```bash
#!/usr/bin/env bash
# qualify-ib-host.sh — idempotent install + sanity + perftest driver
# Usage: ./qualify-ib-host.sh <role> <peer-ip-or-host>
# Roles: server | client
set -euo pipefail

ROLE="${1:?role=server|client}"
PEER="${2:-}"
DEV="${IB_DEV:-mlx5_0}"      # HCA device, override via env
PORT="${IB_PORT:-1}"         # Physical port number
SIZE_LIST="${IB_SIZE_LIST:-8,64,1024,65536,1048576,8388608}"
ITERS="${IB_ITERS:-5000}"
QPS="${IB_QPS:-4}"
LOG_DIR="${LOG_DIR:-./ib-qual-logs}"
mkdir -p "${LOG_DIR}"

log() { printf '[%s] %s\n' "$(date -Iseconds)" "$*" | tee -a "${LOG_DIR}/qual.log"; }

install_rdma_core() {
  if command -v ibstat >/dev/null 2>&1; then
    log "rdma-core already present"
    return
  fi
  if [[ -r /etc/os-release ]]; then . /etc/os-release; fi
  case "${ID:-unknown}" in
    ubuntu|debian)
      sudo apt-get update
      sudo apt-get install -y rdma-core ibverbs-utils infiniband-diags perftest ibutils
      ;;
    rhel|rocky|almalinux|centos)
      sudo dnf install -y rdma-core libibverbs-utils infiniband-diags perftest
      ;;
    sles|opensuse-leap)
      sudo zypper install -y rdma-core libibverbs-utils infiniband-diags perftest
      ;;
    *) log "unknown distro ${ID:-?}; install rdma-core + perftest manually"; exit 2 ;;
  esac
}

load_modules() {
  for m in ib_core ib_uverbs ib_umad rdma_cm rdma_ucm mlx5_core mlx5_ib; do
    if ! lsmod | awk '{print $1}' | grep -qx "$m"; then
      sudo modprobe "$m" || true
    fi
  done
}

sanity_checks() {
  log "ibstat"; ibstat | tee "${LOG_DIR}/ibstat.txt"
  log "ibstatus"; ibstatus | tee "${LOG_DIR}/ibstatus.txt"
  log "iblinkinfo"; iblinkinfo | tee "${LOG_DIR}/iblinkinfo.txt" || true
  log "ibv_devinfo -v"; ibv_devinfo -v -d "${DEV}" | tee "${LOG_DIR}/ibv_devinfo.txt"
  state=$(ibstat "${DEV}" "${PORT}" | awk -F': *' '/State/ {print $2; exit}')
  phys=$(ibstat "${DEV}" "${PORT}" | awk -F': *' '/Physical state/ {print $2; exit}')
  rate=$(ibstat "${DEV}" "${PORT}" | awk -F': *' '/Rate/ {print $2; exit}')
  log "state=${state} phys=${phys} rate=${rate}"
  [[ "${state}" == "Active" ]] || { log "FAIL: port not Active"; exit 3; }
  [[ "${phys}"  == "LinkUp" ]] || { log "FAIL: phys not LinkUp"; exit 3; }
}

counter_snapshot() {
  local tag="$1"
  perfquery -x -a 2>/dev/null > "${LOG_DIR}/perfquery.${tag}.txt" || true
  ibqueryerrors -s PortXmitWait,PortRcvErrors 2>/dev/null \
    > "${LOG_DIR}/ibqueryerrors.${tag}.txt" || true
}

run_test() {
  local tool="$1"; shift
  local tag="$1"; shift
  # perftest's -s takes a single message size, not a list. Iterate
  # over the configured sizes and append one log stanza per size so
  # the matrix in §2.4 can be filled from a single sweep.
  local sizes size out
  IFS=',' read -r -a sizes <<< "${SIZE_LIST}"
  for size in "${sizes[@]}"; do
    if [[ "${ROLE}" == "server" ]]; then
      out="${LOG_DIR}/${tool}.${tag}.s${size}.server.log"
      log "${tool} server:${tag} size=${size} -> ${out}"
      "${tool}" -d "${DEV}" -i "${PORT}" -F --report_gbits -s "${size}" \
        -n "${ITERS}" -q "${QPS}" "$@" \
        > "${out}" 2>&1
    else
      [[ -n "${PEER}" ]] || { log "client requires peer"; exit 2; }
      sleep 2  # wait for server bind
      out="${LOG_DIR}/${tool}.${tag}.s${size}.client.log"
      log "${tool} client:${tag} size=${size} ${PEER}"
      "${tool}" -d "${DEV}" -i "${PORT}" -F --report_gbits -s "${size}" \
        -n "${ITERS}" -q "${QPS}" "$@" "${PEER}" \
        > "${out}" 2>&1
    fi
  done
}

install_rdma_core
load_modules
sanity_checks
counter_snapshot pre

# Bandwidth suite
run_test ib_write_bw write_bw
run_test ib_read_bw  read_bw
run_test ib_send_bw  send_bw

# Latency suite (single QP, --size instead of size-list)
if [[ "${ROLE}" == "server" ]]; then
  ib_write_lat -d "${DEV}" -i "${PORT}" -F --size 8 -n "${ITERS}" \
    > "${LOG_DIR}/ib_write_lat.server.log" 2>&1
else
  sleep 2
  ib_write_lat -d "${DEV}" -i "${PORT}" -F --size 8 -n "${ITERS}" "${PEER}" \
    > "${LOG_DIR}/ib_write_lat.client.log" 2>&1
fi

counter_snapshot post
log "DONE. Logs in ${LOG_DIR}/"
```

Design notes — these are the choices a reviewer should see justified:

- `--report_gbits` prints Gb/s (not GB/s); easier to compare to link
  advertised rate from `ibstat`.
- `-q 4` runs 4 QPs; a single QP typically can't saturate NDR links
  because of per-QP PCIe/HCA bottlenecks. Learners must justify the
  QP count against measured HCA line-rate ceilings on the hardware
  they are qualifying — the "right" QP count is HCA-generation and
  PCIe-generation dependent (ConnectX-6 under PCIe Gen4 behaves
  differently from ConnectX-7 under PCIe Gen5), and the only
  defensible way to set it is a QP scan (`-q 1,2,4,8,16`) producing
  the measured per-QP curve. Quoting a fixed number without a scan
  is a rejection trigger (see §4).
- Counter snapshot before/after lets the review step prove the test
  ran without link errors or credit stalls.
- The script is idempotent (install, modprobe, perfquery all tolerant
  of being re-run).

### 2.3 DOCA-OFED path (variant)

If the learner chose DOCA-OFED, install step is:

```bash
# After downloading the DOCA-OFED tarball for the host OS:
sudo ./mlnxofedinstall --without-fw-update --force
sudo /etc/init.d/openibd restart
```

The rest of the script is identical. The `--without-fw-update` flag
is deliberate: firmware updates belong in a separate maintenance
window, not in the qualification script. The decision memo must
explicitly note that running DOCA-OFED on a kernel it was not built
against (common after distro kernel upgrade) is a failure mode.

### 2.4 Test matrix with expected pass/fail

The matrix below is what the learner fills in on their fabric. The
"expected" column must come from the vendor datasheet for the HCA
and the IBTA line-rate for the port; marketing "peak" numbers belong
in the memo, not the pass column.

| Test | Tool | Message size | Expected | Measured | Pass / fail |
|------|------|-------------:|---------:|---------:|:-----------:|
| Unidir RDMA WRITE BW | `ib_write_bw` | 1 MiB | ≥ 90 % advertised line-rate | _fill_ | _fill_ |
| Unidir RDMA READ BW  | `ib_read_bw`  | 1 MiB | ≥ 85 % advertised line-rate | _fill_ | _fill_ |
| Unidir SEND BW       | `ib_send_bw`  | 1 MiB | ≥ 85 % advertised line-rate | _fill_ | _fill_ |
| RDMA WRITE latency   | `ib_write_lat`| 8 B  | sub-µs on NDR, single hop  | _fill_ | _fill_ |
| Bidir WRITE BW       | `ib_write_bw --bidirectional` | 1 MiB | ≥ 1.8× unidir | _fill_ | _fill_ |
| Multi-QP BW          | `ib_write_bw -q 4..16` | 1 MiB | ≥ unidir (saturated HCA) | _fill_ | _fill_ |

The 90 % / 85 % thresholds are _starting_ points; the learner must
tune them to their HCA's documented achievable fraction of line-rate.
The achievable fraction is HCA-model and PCIe-generation specific
(a ConnectX-7 under PCIe Gen5 x16 achieves a different ceiling than
the same HCA under Gen4 or the same Gen5 slot on a bifurcated card),
so the pass threshold must be sourced from the vendor product brief
/ performance tuning guide for the exact HCA + host-platform combo
under test. Hard-coding 90 % without a cited vendor-published
achievable number is a rejection trigger.

Pass criteria that are _not_ negotiable:

- Port state is Active + LinkUp.
- Advertised rate equals enabled rate (no down-negotiation).
- `PortRcvErrors`, `SymbolErrorCounter`, `LinkErrorRecoveryCounter`,
  `LinkDownedCounter`, `PortXmitDiscards`, `LocalLinkIntegrityErrors`,
  `ExcessiveBufferOverrunErrors` do not increase across the pre/post
  snapshots.
- `VL15Dropped` remains flat (non-flat is an SM/management-traffic
  smell).

## 3. Validation steps

A reviewer runs the script on a pair of hosts and checks:

1. **Script is idempotent.** Re-running on an already-installed host
   does not re-install packages or restart drivers.
2. **Sanity checks block tests on failure.** Flip the port off and
   verify the script exits non-zero before any perftest runs.
3. **Counter diff is zero on a healthy pair.** `diff
   perfquery.pre.txt perfquery.post.txt` on error counters must show
   no increase on PortRcvErrors / LinkErrorRecoveryCounter etc.
4. **Latency and bandwidth files parse.** CSV / log output is
   consumable by downstream dashboards (test with `awk` /
   `perftest --report=histogram` if available).
5. **Negative test.** Run with `-s 8` only on `ib_write_bw` and
   confirm BW << line-rate (expected — proves the test is actually
   measuring what you think).
6. **Reproducibility.** Running the matrix twice on the same hosts
   produces numbers within a stable noise band (typical ≤ 2 % for
   large-message BW, higher for 8-B latency). Document the observed
   noise band rather than asserting a number.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|-----------|--------|----------|
| Decision memo (`rdma-core` vs. DOCA-OFED) with justification | 10 % | Names at least one real trade-off beyond "vendor support" |
| Install step is idempotent and multi-distro aware | 15 % | Handles missing driver, missing module, re-run |
| Sanity checks block on Port / Physical state | 15 % | Exits non-zero on bad link |
| All six perftest rows have measured + expected values | 20 % | No TBDs on submission |
| Pre/post counter diff included and interpreted | 15 % | Any non-zero diff is explained, not ignored |
| Multi-QP vs. single-QP rationale | 10 % | Shows QP scan, not a single hard-coded `-q` |
| No fabricated line-rate "pass" thresholds | 15 % | Thresholds traced to a cited vendor / IBTA number |

Rejection triggers:

- Running perftest without a pre/post counter snapshot.
- Reporting `ib_write_bw` as "line rate" when the port is 1x width.
- Using firmware-update commands inside the qualification script.
- Quoting peak marketing bandwidth as the pass threshold.

## 5. Common mistakes

- **Running tests before the port is Active.** Perftest will hang or
  loop on an IB connection error that is cosmetically similar to a
  slow network. Always gate on `ibstat` state + physical state.
- **Using `-F` incorrectly.** `-F` disables the CPU-frequency check
  in perftest; omit it and the tool refuses to run on hosts whose
  governor isn't `performance`. Keep the `-F` only after confirming
  the governor is set appropriately — otherwise set the governor to
  `performance` and let the test enforce it.
- **Running 1-QP and declaring victory.** Modern HCAs often need
  multiple QPs (and sometimes multiple pinned threads) to saturate
  PCIe → HCA → wire. Always run a QP scan.
- **Ignoring `PortXmitWait`.** Non-zero `PortXmitWait` growth under
  load is the classic sign of downstream credit starvation — the link
  is healthy but the fabric is backpressuring. Record and triage.
- **Mixing DOCA userspace with upstream kernel modules.** Silent
  perf regressions, atomics that quietly fall back to software,
  GPUDirect that silently degrades.
- **Quoting "400 Gb/s" as pass.** NDR is 400 Gb/s per 4x port; the
  achievable fraction depends on PCIe generation, MTU, QP count,
  and MR registration. Always cite the vendor's published achievable
  fraction, not raw IBTA line-rate.
- **Forgetting bidirectional test.** A good unidirectional number
  with a bad bidirectional number points at HCA PCIe-direction
  imbalance; worth catching at qualification time.
- **Not saving the exact driver/firmware versions.** Record
  `ibv_devinfo -v` and `mlxfwmanager --query` (if available) with
  the matrix so the measurement is reproducible later.

## 6. References

Authoritative for this exercise:

- `rdma-core` project (libibverbs, librdmacm, kernel verbs) —
  https://github.com/linux-rdma/rdma-core.
- `perftest` project — https://github.com/linux-rdma/perftest (man
  pages for `ib_write_bw`, `ib_read_bw`, `ib_send_bw`,
  `ib_write_lat`, `ib_read_lat`, `ib_send_lat`).
- `infiniband-diags` project — ships `ibstat`, `ibstatus`,
  `ibv_devinfo`, `iblinkinfo`, `perfquery`, `ibqueryerrors`.
- IBTA Volume 1, Performance Manager chapter — for counter semantics
  used by `perfquery` and the pre/post diff step (see exercise 01
  reference list).

Vendor documentation (clearly labeled as such):

- NVIDIA DOCA-OFED / MLNX_OFED release notes and user manual —
  https://docs.nvidia.com/networking/ (installation steps, supported
  kernels, firmware tool usage).
- NVIDIA HCA product pages for per-device achievable-rate guidance
  (ConnectX-6 / 7 / 8, BlueField-3).

The work-packet-listed sources (OWASP ML Top 10, MITRE ATLAS, NIST
AI RMF) do not apply to this exercise.
