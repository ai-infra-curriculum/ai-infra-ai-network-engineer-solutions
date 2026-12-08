# exercise-02: Parallel Filesystem Fabric-Integration Drill — Solution

## 1. Solution overview

A parallel filesystem (Lustre, IBM Spectrum Scale / GPFS, WekaFS, VAST,
DDN EXAScaler, BeeGFS, DAOS) is useful to an AI cluster only if its
client-to-server path lands on the same RDMA fabric that the training
job actually exercises. This exercise drills the integration seam: how
the FS client discovers the fabric, which network objects it needs on
each side, how to prove it is using RDMA rather than falling back to
TCP, and how to confirm it coexists with collective traffic.

The worked answer uses **Lustre on InfiniBand** as the canonical case
(LNet over `o2ib`) because its tooling is open and readable; the same
mental model is sketched afterwards for GPFS/Spectrum Scale and for
Ethernet/RoCE. The emphasis is on the network checks a fabric engineer
owns, not on the filesystem-admin tasks (OST layout, quotas, etc.).

## 2. Implementation: Lustre on InfiniBand

### 2.1 Target topology

```
+-----------+     +-----------+                  +-------+   +-------+
| Compute01 | ... | ComputeNN |   InfiniBand     |  MDS  |   |  OSSn |
| mlx5_0,2  |     | mlx5_0,2  | <==============> | mlx5_0|   | mlx5_0|
+-----------+     +-----------+   rail-optimised +-------+   +-------+
    |                                 fabric         |            |
    +----- LNet (net type: o2ib0) ---------------------------------
```

Assumptions used in the worked answer:

- Compute nodes present two IB HCAs rail-wired to the same leaves as the
  GPUs (`mlx5_0` = rail0, `mlx5_2` = rail1). The learner can use one or
  both for storage; this answer uses `mlx5_0` only, to keep rail1
  dedicated to NCCL.
- Storage servers (MDS/OSS) connect to the same IB fabric. If the site
  runs a *separate* storage fabric, the only change is that LNet needs
  a routed configuration, which is mentioned in §2.6.

### 2.2 Install-time preconditions (verify, do not reconfigure)

```bash
# Kernel modules present on client.
lsmod | grep -E 'ib_core|mlx5_ib|rdma_cm|lnet|lustre'

# OFED / DOCA stack version.
ofed_info -s

# LNet driver can see an IB interface.
modinfo ko2iblnd | grep -E 'version|srcver'
```

Treat a missing module as a stop condition; do not try to work around
it with a TCP LNet on the same mount.

### 2.3 Configure and inspect LNet

LNet is Lustre's network layer. For InfiniBand it registers the
`o2ib<N>` net type.

```bash
# Configure once per net type/interface.
lnetctl net add --net o2ib0 --if ib0

# Persist (kernel module param style); prefer /etc/lnet.conf on recent
# versions and load with:
lnetctl import </etc/lnet.conf
```

Verify LNet is up on the correct interface and no TCP net type is also
bound for Lustre:

```bash
lnetctl net show --verbose
#  net:
#    - net type: o2ib0
#      local NI(s):
#        - interfaces:
#            0: ib0
#          status: up
#          ...
```

The following three checks must all pass:

1. `status: up` on an `o2ib` net type, not `tcp`.
2. The `interfaces` list matches the intended HCA port (e.g., `ib0`,
   not an accidental `eth0`).
3. `lnetctl peer show --verbose` reports the MDS NIDs (e.g.,
   `10.0.0.10@o2ib0`) as `alive`.

### 2.4 Mount and prove the path is RDMA

```bash
# Mount; the MGS is named with its NID.
mount -t lustre 10.0.0.10@o2ib0:10.0.0.11@o2ib0:/scratch /mnt/scratch

# Smoke test the mount.
df -hT /mnt/scratch
lfs df -h   /mnt/scratch
lfs check servers
```

Prove RDMA is in use (not an LNet TCP fallback):

```bash
# ko2iblnd stats (the IB variant of LNet) must be present and
# accumulating messages. If instead ksocklnd is active, you are on TCP.
cat /sys/kernel/debug/lnet/ko2iblnd_stats 2>/dev/null \
  || cat /sys/kernel/debug/lnet/stats

# Server-visible proof: NIC counters move during traffic, specifically
# the RDMA WRITE / READ counters, not just the raw packet counters.
mlnx_perf -i mlx5_0 -c 1
# or:
ethtool -S mlx5_0 | grep -E 'rdma|out_of_buffer|duplicate'
```

Run a load against the mount to make the counters move:

```bash
# Simple write benchmark that respects striping; do NOT use dd here —
# it is single-stream and misses OST parallelism.
mpirun -n 16 --host compute01,compute02 \
  ior -a POSIX -w -F -b 1g -t 1m -o /mnt/scratch/ior.$HOSTNAME
```

Interpretation checklist:

- `o2ib` LNet counters advance (messages sent, messages received).
- `ksocklnd` counters are flat (TCP LNet not engaged).
- NIC port counters show RDMA ops, not just raw send/recv.
- `lfs check servers` reports every OSS/OST as active.

### 2.5 Coexistence with collectives

Running a parallel-FS client on the same HCAs as NCCL is only safe if
either (a) traffic is partitioned by Service Level / Traffic Class, or
(b) the FS traffic is small compared to collective bandwidth demand.

Minimum checks a fabric engineer must run:

```bash
# Service Level assigned to LNet (IB).
lnetctl net show --verbose | grep -E 'tos|SL|traffic class'

# UFM / OpenSM: confirm the SL-to-VL map and that storage SL has
# shaping separate from the collectives SL. (UFM UI or opensm.conf.)

# On a running job, snapshot congestion counters.
ibnetdiscover > /tmp/fabric.topo
perfquery -x -a   # extended counters per port; look at PortXmitWait.
```

Red flag: growing `PortXmitWait` on the ISL ports carrying storage
during an active NCCL AllReduce means the two workloads are contending.
The fix is QoS partitioning (separate SL/VL, separate PFC priority on
RoCE), or moving storage to the second rail, not throwing more
bandwidth at it.

### 2.6 Separate storage fabric (LNet routers)

If MDS/OSS live on a different IB subnet from the compute hosts:

```bash
# On the router node, both nets configured and 'forwarding: enabled'.
lnetctl net add --net o2ib0 --if ib0        # compute-side
lnetctl net add --net o2ib1 --if ib1        # storage-side
lnetctl set routing 1
lnetctl export                              # persist

# On compute clients, teach LNet about the gateway.
lnetctl route add --net o2ib1 --gateway 10.0.0.254@o2ib0
```

Verify:

```bash
lnetctl route show
lnetctl peer show --verbose      # OSS NIDs must appear via the router
```

### 2.7 Same model, other filesystems (abridged)

| FS | RDMA-enabling knob | Fabric-side proof |
| --- | --- | --- |
| IBM Spectrum Scale (GPFS) | `mmchconfig verbsRdma=enable`, `verbsPorts="mlx5_0/1 mlx5_2/1"`, `verbsRdmaCm=enable` where NSD-over-RDMA is desired | `mmdiag --rdma`, `mmlsconfig verbs*`, NIC RDMA counters |
| WekaFS | WEKA "DPDK" or "In-Kernel" client on the IB/RoCE HCA; weka cluster drive-containers bound to the same ports | `weka cluster container`; mlx counters |
| VAST | DBoxes advertise NFS-over-RDMA endpoints; see exercise-03 | `mount -o rdma`; `mountstats /mnt/...` |
| DAOS | libdaos uses libfabric (`ofi+verbs` or `ofi+cxi`); per-engine config | `daos_engine --help`, fabric provider in logs |

<!-- Note: deeper per-vendor validation commands for VAST and WekaFS
beyond the user-facing probes above are vendor-documentation-specific
and intentionally out of scope for this fabric-side drill. -->

## 3. Validation steps

1. Attach `lnetctl net show --verbose` and `lnetctl peer show --verbose`
   outputs confirming an `o2ib` net type is up and the MDS/OSS NIDs are
   alive.
2. Attach a `mount` command and its `lfs df -h` / `lfs check servers`
   output.
3. Capture `/sys/kernel/debug/lnet/ko2iblnd_stats` (or equivalent for
   the FS in use) before and after a 60-second load.
4. Run a multi-node IOR (or vendor-equivalent) write+read and show
   aggregate throughput plus per-client NIC RDMA counter deltas.
5. Produce a one-page diagram showing: compute HCA → LNet net type →
   leaf switch → spine → MDS/OSS HCA, with the SL/VL or TC used for
   storage traffic labelled.
6. If storage shares a HCA rail with collectives, include a NCCL
   bandwidth test (`nccl-tests all_reduce_perf`) run with and without
   concurrent IOR load and report the delta.

## 4. Rubric / review checklist

| # | Criterion | Weight |
| - | --- | --- |
| R1 | Correct LNet (or vendor-equivalent) net type bound to the correct HCA, evidence attached. | 15% |
| R2 | RDMA path proven, not TCP fallback (ko2iblnd vs ksocklnd, or `verbs=enable` + `mmdiag --rdma`). | 20% |
| R3 | End-to-end mount works and a multi-client throughput run is attached. | 15% |
| R4 | Fabric QoS mapping for storage traffic is documented (SL/VL or PFC prio / TC). | 15% |
| R5 | Coexistence test with collectives is run or, if infeasible, the risk is explicitly analysed. | 15% |
| R6 | Topology diagram ties compute HCA → fabric → storage HCA with named interfaces. | 10% |
| R7 | Failure modes acknowledged: router loss, MDS flap, HCA failover, TCP fallback. | 10% |

Pass bar: ≥ 70% total *and* R2 scored.

## 5. Common mistakes

- Configuring LNet on `tcp` by accident ("it mounted, so it must be
  right") — always inspect the net type, not just the mount.
- Binding LNet to the rail dedicated to NCCL, then discovering a
  collective regression under I/O load. Default storage onto rail0 and
  leave rail1 clean unless a second rail is explicitly reserved for
  storage.
- Treating a single-client `dd` throughput number as validation. A
  parallel FS is parallel; IOR with ≥ 4 clients and multiple stripes is
  the minimum useful test.
- Forgetting the LNet router case. When storage sits on a different IB
  partition, mounts succeed intermittently via out-of-subnet routing
  oddities and fail under load.
- Not documenting the SL/VL or TC the FS runs on. The exercise is a
  *fabric* integration drill; "it works on the host" is not evidence.
- Measuring with caches warm; parallel-FS clients cache aggressively.

## 6. References

- Lustre Operations Manual, "Configuring LNet", "Configuring Lustre
  Networking", "LNet Routers":
  <https://doc.lustre.org/lustre_manual.xhtml>
- Whamcloud / OpenSFS, `lnetctl` reference:
  <https://wiki.lustre.org/LNet_Router_Config_Guide>
- IBM Spectrum Scale (GPFS) *Administration Guide* — "RDMA" and
  `verbsRdma` chapter:
  <https://www.ibm.com/docs/en/storage-scale> (section titled
  "Configuring IBM Spectrum Scale to use RDMA").
- NVIDIA / Mellanox, *HPC-X and MLNX_OFED User Manual* — `mlnx_perf`,
  `perfquery`, and IB counter semantics:
  <https://docs.nvidia.com/networking/display/mlnxofedv/>
- OpenFabrics Alliance, `perftest` tool set:
  <https://github.com/linux-rdma/perftest>
- IOR / mdtest benchmark suite:
  <https://ior.readthedocs.io/en/latest/>

<!-- Source-policy note: the role-level approved sources (OWASP ML Top 10,
MITRE ATLAS, NIST AI RMF) are security/governance frameworks and are
not substantively authoritative for parallel-filesystem fabric
integration. The references above are the relevant official docs. -->
