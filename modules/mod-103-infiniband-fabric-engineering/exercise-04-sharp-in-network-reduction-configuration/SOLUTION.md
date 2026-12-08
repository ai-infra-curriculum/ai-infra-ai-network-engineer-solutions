# mod-103 / exercise-04 — SHARP In-Network Reduction Configuration & Evaluation

## 1. Solution overview

SHARP (Scalable Hierarchical Aggregation and Reduction Protocol) is
NVIDIA's in-network aggregation protocol that offloads collective
operations (Allreduce, Reduce, Broadcast, Barrier) into Quantum /
Quantum-2 switch silicon, so reduction traffic does not have to
traverse all endpoint pairs in a ring/tree. SHARPv2 extends this
with streaming aggregation for large tensors and multiple parallel
aggregation trees.

The exercise asks the learner to:

1. Build the mental model of how SHARP plugs into the stack (SM →
   SHARP Aggregation Manager → switch aggregation nodes → HCAs →
   HCOLL/NCCL plugin).
2. Produce a working `sharp_am` + switch configuration for a small
   fat-tree.
3. Run the stock `sharp_benchmark` and a NCCL Allreduce with the
   SHARP plugin, with and without SHARP, and present the comparison.
4. Reason about when SHARP helps (large allreduce, many participants,
   bandwidth-bound) vs. when it doesn't (small messages, latency-
   bound on few nodes, non-allreduce collectives).

The exercise is vendor-specific by construction: SHARP is a NVIDIA
protocol, not an IBTA spec feature. Learners must cite NVIDIA docs
as the authoritative source and note this explicitly.

## 2. Worked answer / Implementation

### 2.1 Stack diagram (what talks to what)

```
          SM (OpenSM or UFM)
                 |
                 | (SA / MAD)
                 v
       ┌──────────────────────┐
       │  sharp_am (daemon)   │  Aggregation Manager: discovers
       └─────────┬────────────┘  SHARP-capable switches, builds
                 |                reduction trees, tears them down.
       SHARP management MADs
                 |
                 v
     Quantum / Quantum-2 switches with SHARP ASIC capability
                 ^
                 | SHARP data MADs / reduction packets
                 |
        HCAs on compute hosts
                 |
                 v
     libsharp (userspace) + HCOLL / NCCL plugin
                 ^
                 |
          MPI / NCCL app
```

Required components, and where they come from:

- `sharp_am` — from the NVIDIA HPC-X package (bundled with DOCA-OFED
  or downloadable separately).
- `libsharp.so` + `sharp_coll_*` plugins — from HPC-X.
- NCCL plugin: `nccl-rdma-sharp-plugins`
  (https://github.com/Mellanox/nccl-rdma-sharp-plugins). This is
  what NCCL dlopen's at runtime.
- HCOLL plugin inside HPC-X MPI for OpenMPI / Intel MPI users.
- Switch firmware with SHARPv2 capability enabled.
- Subnet manager (OpenSM or UFM) must be up — `sharp_am` relies on
  SA queries to discover the fabric. SHARP does not replace the SM.

### 2.2 Minimum viable configuration

`sharp_am` host (typically co-located with the SM host):

```bash
# From HPC-X install root
export HPCX_HOME=/opt/hpcx                          # adjust to your install
source ${HPCX_HOME}/hpcx-init.sh
hpcx_load

# Validate SHARP userspace sees the fabric
sharp_hello -d mlx5_0 -p 1

# Start aggregation manager (foreground, for lab; use systemd unit in prod)
sharp_am \
  --ib-dev mlx5_0:1 \
  --log_file /var/log/sharp_am.log \
  --log_verbosity info \
  --fabric-update-interval 60 \
  --topology-file /etc/sharp/topology.cfg \
  --conf_file /etc/sharp/sharp_am.cfg
```

The `sharp_am` command line is a moving target across HPC-X releases
— long options have been renamed between major versions (for
example, `--conf_file` vs. `--config-file`, `--log_file` vs.
`--log-file`), and defaults for things like
`--fabric-update-interval` have changed with SHARPv2 rollouts. The
invocation above is the HPC-X 2.1x / 2.2x shape; operators must
run `sharp_am --help` on the installed HPC-X build and reconcile
each flag against the HPC-X release notes before dropping this
into a production systemd unit.

Minimal `sharp_am.cfg` fragment (illustrative — tune to the fabric):

```ini
# Number of concurrent reduction trees to maintain
num_streaming_aggregation_trees = 2
# Minimum number of HCAs required to build an aggregation group
min_group_size = 4
# Reduce timeout (seconds) before releasing an idle tree
tree_idle_timeout_sec = 300
# Enable SHARPv2 streaming aggregation
sharpv2_enable = yes
```

Switch side: switches need the SHARP license / feature-flag enabled
(Quantum-2 ships with the ASIC; feature is enabled via Onyx CLI on
NVIDIA Spectrum/Quantum OS or via UFM policy). Confirm via:

```bash
# On a managed NVIDIA switch (Onyx)
show ib sharp
show ib sharp aggregation-nodes
```

The command names above are the NVIDIA Onyx (formerly MLNX-OS) form;
newer NVIDIA Quantum / Spectrum switches that run NVOS (NVIDIA
Network OS) use a different CLI grammar, and UFM-managed fleets
typically surface the same information through the UFM UI rather
than a switch-local shell. Operators must identify the actual NOS
(Onyx vs. NVOS vs. UFM-managed) on the installed switch and use
the SHARP-enablement verb from that NOS's reference guide rather
than copying the Onyx snippet verbatim.

NCCL side (on compute nodes):

```bash
# Point NCCL at the SHARP-capable plugin
export LD_LIBRARY_PATH=/opt/hpcx/sharp/lib:/opt/hpcx/nccl_rdma_sharp_plugin/lib:${LD_LIBRARY_PATH}
export NCCL_PLUGIN_P2P=ib
export NCCL_COLLNET_ENABLE=1          # enable CollNet (SHARP) path in NCCL
# Optional tuning
export NCCL_IB_HCA=mlx5_0,mlx5_2,mlx5_4,mlx5_6
export SHARP_COLL_LOG_LEVEL=3
```

NCCL will fall back to its ring / tree algorithms if the CollNet /
SHARP path fails to initialize; confirm the path is actually used
by reading NCCL's `NCCL_DEBUG=INFO` output for
`NET/Plugin: Loaded net plugin` and `CollNet: enabled`.

### 2.3 Evaluation harness

Two measurements, each with SHARP enabled and disabled:

```bash
# SHARP's own benchmark (reduction over libsharp directly)
sharp_benchmark -d mlx5_0 -p 1 -s 4194304 -n 1000 \
  --sharp_coll_enable=yes   > sharp.on.log 2>&1

sharp_benchmark -d mlx5_0 -p 1 -s 4194304 -n 1000 \
  --sharp_coll_enable=no    > sharp.off.log 2>&1
```

```bash
# NCCL allreduce, bundled nccl-tests
# ON (CollNet enabled)
NCCL_COLLNET_ENABLE=1 mpirun -np ${N_RANKS} ./build/all_reduce_perf \
  -b 8 -e 8G -f 2 -g 1 -c 1 > nccl.sharp.on.log

# OFF (force ring/tree)
NCCL_COLLNET_ENABLE=0 mpirun -np ${N_RANKS} ./build/all_reduce_perf \
  -b 8 -e 8G -f 2 -g 1 -c 1 > nccl.sharp.off.log
```

Report shape:

| Message size | Participants | Allreduce BW SHARP off | Allreduce BW SHARP on | Delta | Notes |
|-------------:|-------------:|-----------------------:|----------------------:|------:|------|
| 8 B          | 8            | _fill_                 | _fill_                | _fill_ | latency-bound, minimal win |
| 1 MiB        | 8            | _fill_                 | _fill_                | _fill_ | |
| 128 MiB      | 8            | _fill_                 | _fill_                | _fill_ | expect largest win |
| 1 GiB        | 32           | _fill_                 | _fill_                | _fill_ | tree utilization matters |

Learners must **measure and report**, not quote headline numbers
from NVIDIA marketing. The quantitative pass bar is: SHARP's
large-message Allreduce bandwidth is measurably higher than the
baseline, and small-message latency is not worse. Any specific
"Nx improvement" claim must be a measurement, with the exact scale
and HCA / switch generation named. Vendor-published SHARP win
factors have shifted across Quantum generations as SHARPv2 streaming
aggregation matured, so the only defensible number in the report is
the one the learner produced on their fabric, with the pre/post
counters and the NCCL `NCCL_DEBUG=INFO` CollNet lines attached as
evidence.

### 2.4 When SHARP helps vs. doesn't (one paragraph each)

**Helps.** Large-message Allreduce where the ring/tree algorithms
have the endpoints shuttle 2·(N−1)/N of the tensor; SHARP pushes
reduction into the switch, so each endpoint sends O(tensor) once
and receives O(tensor) once. Benefit grows with number of
participants and tensor size. Best on fat-tree topologies with
adequate aggregation-node capacity.

**Doesn't (or marginally).** Small messages (latency dominated;
tree-build overhead eats the win). Non-Allreduce collectives where
SHARP support is thinner or absent. Topologies without enough
SHARP-capable aggregation nodes between the endpoints. Workloads
whose effective participant count is small (< 4).

## 3. Validation steps

1. **`sharp_hello` returns success** from every compute host and
   reports a non-zero number of discovered SHARP-capable
   aggregation nodes.
2. **`sharp_am` log** on startup lists the discovered aggregation
   nodes and builds at least one tree on first benchmark run.
3. **NCCL `NCCL_DEBUG=INFO` output** on every rank shows `CollNet`
   enabled and a plugin version loaded; grep for `CollNet` and
   `NET/Plugin`.
4. **Benchmark delta is positive on large messages**, and
   latency-bound points do not regress materially.
5. **Fabric counters are clean** across the test — no
   `PortRcvErrors` growth, no excessive `PortXmitWait` on the
   aggregation-node links.
6. **Negative test** — stop `sharp_am`, re-run NCCL, confirm the
   job completes but with SHARP disabled (CollNet falls back) and
   that the fallback is loud enough to catch in telemetry.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|-----------|--------|----------|
| Stack diagram names every real component | 10 % | SM, sharp_am, switch, HCA, libsharp, NCCL/HCOLL plugin |
| `sharp_am` starts and discovers aggregation nodes | 15 % | Log pasted into report |
| Switch SHARP enablement verified | 10 % | CLI output in report |
| NCCL CollNet path proven (not just configured) | 15 % | `NCCL_DEBUG` evidence |
| Measurements for both `sharp_benchmark` and nccl-tests | 20 % | 4+ data points per mode |
| Clean counters across the benchmark | 10 % | Pre/post `perfquery -x` diff |
| Negative test / fallback behavior documented | 10 % | Shown in report |
| "When SHARP doesn't help" paragraph | 10 % | Named, not hand-waved |

Rejection triggers:

- Quoting marketing speed-up numbers rather than measurements.
- Treating SHARP as part of IBTA spec (it is a vendor protocol).
- Enabling SHARP without a working SM (sharp_am depends on SA
  queries).
- Running a single data point and declaring it "faster".

## 5. Common mistakes

- **Forgetting `NCCL_COLLNET_ENABLE=1`.** CollNet is off by default
  in many NCCL builds; the SHARP plugin exists but isn't engaged.
- **Running sharp_am on a host that can't reach the fabric.** The
  AM must have an IB port into the subnet it manages.
- **Running two sharp_am instances.** Two AMs fighting for
  aggregation-tree build is a fast way to destabilize the fabric.
- **Expecting SHARP to accelerate small-message latency.** Tree-
  build and management overhead usually dominate; SHARP's
  advertised win is on large bandwidth-bound reductions.
- **Not verifying the plugin loaded.** NCCL's silent fallback to
  ring/tree is the most common failure mode: everything "works" but
  you're not using SHARP. Always grep `NCCL_DEBUG` output.
- **Ignoring switch-side enablement.** If the aggregation ASIC
  feature flag is off on the switch, the AM can't build trees even
  though userspace reports success.
- **Mixing HPC-X versions across the fleet.** The AM, libsharp, and
  NCCL plugin should come from the same HPC-X bundle — mismatches
  manifest as tree-build errors.
- **Using SHARP without `ftree` or an equivalent structured
  topology.** The exercise 07 routing material explains why an
  unstructured routing engine undermines SHARP's assumption of
  tree-shaped reduction paths.

## 6. References

Authoritative for this exercise (vendor — SHARP is not an IBTA
spec):

- NVIDIA HPC-X documentation (SHARP section) —
  https://docs.nvidia.com/networking/ (search "HPC-X SHARP").
- NVIDIA SHARP user manual / release notes bundled with HPC-X.
- `nccl-rdma-sharp-plugins` project —
  https://github.com/Mellanox/nccl-rdma-sharp-plugins.
- NCCL documentation — https://docs.nvidia.com/deeplearning/nccl/
  (CollNet / plugin behavior, `NCCL_DEBUG`, `NCCL_COLLNET_ENABLE`).
- `nccl-tests` — https://github.com/NVIDIA/nccl-tests (allreduce
  benchmark harness).

Open-source bits:

- `rdma-core`, `infiniband-diags` (counter snapshots during the
  benchmark).
- OpenSM (SA queries used by `sharp_am`).

Work-packet-listed security sources (OWASP ML Top 10, MITRE ATLAS,
NIST AI RMF) do not apply and are not cited.
