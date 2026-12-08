# exercise-04 — RCCL / oneCCL / MSCCL / UCX / libfabric Compare · Reference Solution

## 1. Solution overview

This exercise asks the learner to place five different projects on the same
map so they stop being treated as interchangeable keywords. The five are
**not** at the same layer:

- **NCCL / RCCL / oneCCL** are *collective-communication libraries* exposing
  all-reduce, all-gather, broadcast, reduce-scatter, send/recv to deep-learning
  frameworks. They differ mainly in which GPU vendor they target.
- **MSCCL** is a *programmable scheduler* that sits on top of NCCL/RCCL and
  lets you ship custom collective algorithms as compiled schedules.
- **UCX** is a *unified communication abstraction* used by MPI implementations,
  NCCL's plugin network, and others. It is below the collective-library layer.
- **libfabric** (OFI) is a *fabric API* with providers for IB verbs, RoCE,
  EFA, TCP, SHM, etc. It sits below UCX-style abstractions in deployments
  that use it, and is directly the net plugin for NCCL in AWS/GCP clouds.

The output is a comparison matrix, an "which of these do I pick for X" table,
and a worked rationale for one realistic design choice.

## 2. Implementation

### 2.1 Layer map

```
   Framework (PyTorch, JAX, TensorFlow)
                │
   Collective API (ncclAllReduce, ccl::allreduce, MPI_Allreduce, …)
                │
   ┌────────────┴────────────┬──────────────┬──────────────┐
   NCCL (NVIDIA)              RCCL (AMD)     oneCCL (Intel)  MPI (Open MPI / MPICH)
   │     ▲                    │              │               │
   │     └── MSCCL schedules  │              │               │
   │                          │              │               │
   ▼                          ▼              ▼               ▼
         Net plugin / transport layer
         (NCCL net plugin, OFI provider, UCX, verbs direct)
                │
   ┌────────────┴────────────┐
   UCX                         libfabric (OFI)
   │                           │
   ▼                           ▼
   Fabric drivers (IB verbs, RoCE, EFA, TCP, shared memory, NVLink/P2P)
```

### 2.2 Matrix

| Project | Layer | Primary purpose | GPU/CPU scope | Transports | Where it lives in an AI stack |
|---|---|---|---|---|---|
| **NCCL** | Collective library | GPU collectives for DL training | NVIDIA GPUs | NVLink/NVSwitch (P2P), PCIe/SHM, IB verbs, TCP, plugin net (OFI/EFA/TCPX) | Direct backend for PyTorch/JAX on NVIDIA. |
| **RCCL** | Collective library | API-compatible NCCL port for AMD | AMD ROCm GPUs | xGMI (AMD GPU interconnect), PCIe, verbs, TCP; UCX/OFI integrations in flux | ROCm PyTorch, HPC apps on AMD. |
| **oneCCL** | Collective library | Intel's distributed CCL | Intel CPUs + GPUs (Xe/Habana) | MPI (via Intel MPI), OFI, SHM | Intel Extension for PyTorch, Habana training stacks. |
| **MSCCL** | Collective scheduler | Programmable algorithms on NCCL/RCCL | NVIDIA (upstream), AMD | Uses NCCL/RCCL transports | Custom all-reduce/all-to-all schedules for topologies NCCL's generic tuner does not cover. |
| **UCX** | Unified-comm library | High-level comm primitives for MPI + others | CPU + GPU-aware | Verbs, RoCE, TCP, SHM, CUDA IPC, ROCm | Backend for Open MPI (`pml ucx`), MPICH (`ch4:ucx`); NCCL net plugin on some systems. |
| **libfabric (OFI)** | Fabric API | Thin, provider-based network API | CPU + GPU-aware providers | Verbs, EFA, PSM3, TCP, SHM, CXI (Slingshot), opx | Backend for Open MPI (`mtl ofi`), NCCL via `aws-ofi-nccl`, HPE/Cray MPI. |

### 2.3 "Which do I pick for X"

| Situation | Pick | Why |
|---|---|---|
| NVIDIA GPU training on InfiniBand or RoCE | **NCCL** | Vendor-native, best-tuned path; CollNet/SHARP integration. |
| NVIDIA GPU training on AWS EFA | **NCCL + `aws-ofi-nccl` (libfabric)** | AWS network plugin exports EFA through OFI; NCCL remains the collective API. |
| AMD GPU training on IB/RoCE | **RCCL** | API-compatible with NCCL; the same framework code works. |
| CPU-only distributed training | **oneCCL** or **Open MPI** | GPU-specific libraries add no value on pure CPU. |
| Heterogeneous HPC code that is not DL-framework-hosted | **MPI (Open MPI / MPICH)** | Standard API, long-lived tooling, and interoperable with vendors. |
| Research into a new collective algorithm or topology | **MSCCL** on top of NCCL/RCCL | Schedules are compiled from a DSL; avoids forking NCCL. |
| Writing a new transport plugin for NCCL | Target **libfabric** or implement the **NCCL net plugin API** | Portable to any OFI-enabled fabric vs. tying to a vendor verbs stack. |
| MPI wanting GPU-aware point-to-point | Open MPI with **UCX** (or **OFI**) | UCX has mature CUDA IPC support; OFI is the AWS/Cray/HPE path. |

### 2.4 Worked rationale — "my team wants gradient all-reduce on 1,024 MI300X GPUs"

- Framework: ROCm PyTorch → the DL path is `torch.distributed` →
  **RCCL** as the collective backend.
- Fabric: 400G RoCEv2.
- Transport: RCCL's verbs path on each HCA; pin NICs with the AMD equivalents
  of NCCL's `NCCL_IB_*` knobs (RCCL inherits the names).
- MPI? Only for launch (`mpirun`/`srun`), not for data plane. Data plane stays
  in RCCL.
- Custom collectives: likely not needed for standard all-reduce at 1,024 GPUs.
  If a specific topology (e.g., a torus) is being evaluated and the ROCm port
  of MSCCL supports it, prototype a schedule there rather than patching RCCL.
- UCX / libfabric: neither is on the critical path for this stack today. Keep
  them in mind if the team also runs a non-DL HPC workload on the same
  cluster.

### 2.5 What this comparison does *not* cover

- API-level benchmarking numbers across libraries. These are topology- and
  version-dependent and should come from a measured sweep on the target
  cluster, not a static table.
- Vendor-specific extensions like NCCL's CollNet or NVLS; see the module's
  NCCL-focused exercises for those.

## 3. Validation steps

- Map each project to a real file/library path on your cluster:
  `ldconfig -p | grep -E 'nccl|rccl|oneccl|ucx|fabric|ofi'`.
- For each library you list as "in use", run its smallest hello: `nccl-tests`
  for NCCL, `rccl-tests` for RCCL, `ucx_info -d` for UCX, `fi_info` for
  libfabric.
- Check the MPI you actually ship: `ompi_info --param pml all` /
  `ompi_info --param btl all` for Open MPI; verify the UCX or OFI provider is
  present and selected on your fabric.
- Verify for each row of §2.3 that the pick lines up with the artefacts
  actually deployed in the cluster images.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|---|---|---|
| Correctly places each project on a layer | 20% | Collective library vs. scheduler vs. unified-comm vs. fabric API all distinguished. |
| Does not conflate RCCL with UCX or libfabric | 15% | Called out explicitly. |
| Identifies which stacks naturally pair | 15% | Open MPI + UCX/OFI; NCCL + OFI plugin for EFA; etc. |
| Picks the right project for 3+ realistic scenarios | 20% | Section 2.3 table or equivalent. |
| Avoids inventing performance numbers | 10% | No unsupported benchmark claims. |
| Walks a worked rationale end-to-end | 10% | §2.4 or equivalent. |
| References the official project docs for each | 10% | Six links present. |

## 5. Common mistakes

- Treating MSCCL as "a replacement for NCCL". MSCCL compiles custom
  schedules that NCCL (or RCCL) executes.
- Assuming oneCCL works for NVIDIA GPUs. It targets Intel hardware.
- Confusing UCX and libfabric — they are overlapping, competing abstractions
  at a similar layer; both back MPI implementations and sometimes NCCL.
- Picking MPI as the data-plane collective for DL training on GPUs. For
  GPU-to-GPU DL collectives, NCCL/RCCL are the normal choice; MPI usually
  does launch + host-side control.
- Claiming performance deltas between libraries without a measurement on the
  target cluster.
- Forgetting that the "AWS EFA" story is NCCL on top of `aws-ofi-nccl` on top
  of libfabric's EFA provider — three layers, not one.

## 6. References

- NVIDIA NCCL documentation:
  https://docs.nvidia.com/deeplearning/nccl/user-guide/
- AMD RCCL repository (API-compatible NCCL port):
  https://github.com/ROCm/rccl
- Intel oneCCL (part of oneAPI) documentation:
  https://uxlfoundation.github.io/oneAPI-spec/spec/elements/oneCCL/source/index.html
  https://github.com/uxlfoundation/oneCCL
- Microsoft MSCCL / MSCCL++ repositories:
  https://github.com/microsoft/msccl
  https://github.com/microsoft/mscclpp
- UCX project — unified communication X:
  https://openucx.org/
  https://github.com/openucx/ucx
- Libfabric (OpenFabrics Interfaces — OFI):
  https://ofiwg.github.io/libfabric/
  https://github.com/ofiwg/libfabric
- AWS OFI NCCL plugin (EFA bridge from NCCL to libfabric):
  https://github.com/aws/aws-ofi-nccl
- Open MPI runtime (UCX and OFI as transport selectors):
  https://www.open-mpi.org/doc/
