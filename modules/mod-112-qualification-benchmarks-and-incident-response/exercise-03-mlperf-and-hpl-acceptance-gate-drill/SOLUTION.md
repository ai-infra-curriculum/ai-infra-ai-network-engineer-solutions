# exercise-03 — MLPerf and HPL Acceptance Gate Drill · Reference Solution

## 1. Solution overview

The burn-in protocol (exercise-01) and the microbenchmark sweep
(exercise-02) show whether the fabric *could* move bytes. Acceptance
gates show whether the full stack delivers to users. Two reference
workloads sit at opposite ends of that stack:

- **HPL** (High-Performance Linpack) — dense double-precision GEMM,
  mostly intra-node compute with some global communication. If a cluster
  cannot sustain a credible fraction of its peak flops under HPL, no
  training workload will either.
- **MLPerf** (MLCommons) — reference training / inference benchmarks that
  exercise the real stack: dataloader, framework, NCCL collectives,
  checkpointing. The submission rules define exactly what counts as a
  valid run, which is why it is useful as an acceptance witness.

This drill produces:

- A runbook for standing up both benchmarks on a newly built cluster.
- Gate definitions — which number, measured how, and under what rules,
  counts as "accepted".
- A rehearsal plan (dry-run, targeted scale, full-scale) so an acceptance
  attempt is not the first time the workload has ever run on the pod.
- A rubric for grading learner-authored acceptance plans.

### Scope and non-scope

- *In-scope*: driving HPL and MLPerf as *acceptance gates* — i.e., as
  pass/fail witnesses, not as research experiments to tune away from
  defaults.
- *Not in-scope*: submitting results to MLCommons. Internal acceptance
  runs may follow the MLPerf rules for discipline but they are not
  submissions.
- *Assumed context*: the pod has already passed P0–P4 of the burn-in
  protocol. If HPL or MLPerf is the *first* workload on the pod,
  acceptance failures will be diagnosed by walking back through the
  earlier phases, which is slow and expensive.

## 2. Implementation — the drill

### 2.1 HPL acceptance gate

#### 2.1.1 Build

- Use an MPI build matched to the site's launcher (OpenMPI or MPICH,
  with UCX / OFI configured for RDMA transport).
- Use an HPL configured against NVIDIA's `hpl-ai` or
  `hpl-nvidia-opt-cuda` container when running on GPUs; CPU HPL does
  not meaningfully exercise an AI pod.
- Freeze the binary (container image digest or RPM version) alongside
  the acceptance record so a later re-run is reproducible.

#### 2.1.2 Tuning the input deck

HPL's input file (`HPL.dat`) has a handful of knobs that matter. The
acceptance-gate goal is *not* to chase the maximum Rmax — it is to
confirm the cluster hits the contracted Rmax within tolerance. Use the
vendor-published tuned deck for the SKU where one exists; where one
does not, follow the HPL tuning guide for `N`, `NB`, `P`, `Q`:

- `N` (problem size): sized so memory use is ≈ 80% of total node memory
  (`N ≈ sqrt(0.8 × total_bytes / 8)`); below 60% under-uses the system,
  above 90% risks OOM during pivoting.
- `NB` (block size): the vendor-recommended value for the GPU SKU
  (256 / 384 / 512 are typical for H100).
- `P × Q`: `P ≤ Q` and `P × Q = nprocs`; close to square is best. For
  1024 processes a `32 × 32` grid is the standard choice.

`HPL.dat` and `mpirun`/`srun` invocations are committed to the
acceptance directory before the run, not reconstructed after.

#### 2.1.3 Running

```bash
# One rank per GPU, one GPU per rank. Process binding to NUMA domain
# matters; vendor containers set it correctly, but verify with
# `nvidia-smi topo -m`.
srun --nodes=128 --ntasks-per-node=8 --gpus-per-node=8 \
     --cpus-per-task=16 --exclusive \
     --container-image=nvcr.io/nvidia/hpl-benchmarks:current \
     --container-mounts=/workspace:/workspace \
     bash -lc 'cd /workspace && mpirun -np 1024 ./xhpl'
```

Environment: `NCCL_DEBUG=WARN`, `UCX_NET_DEVICES` pinned to the compute
fabric, `CUDA_DEVICE_ORDER=PCI_BUS_ID` to make the GPU index stable
across runs. Store the environment in `env.txt` next to `HPL.out`.

#### 2.1.4 Gate criteria

- `HPL.out` reports `PASSED` residual check for every column; a single
  failed residual column is a fail (it indicates non-determinism, which
  is almost always a hardware or driver fault at this scale).
- Reported Tmax (seconds) within ±5% of the vendor-published number for
  the same `N`, `NB`, `P × Q`, SKU, and node count — or within the
  contract-specified tolerance if that is tighter. Faster-than-spec is
  not a fail but *is* investigated; it is often a sign the problem size
  was mis-set.
- Rmax/Rpeak ratio (efficiency) within the contracted band (common SKU
  efficiencies on tuned H100 pods are documented by NVIDIA; use the
  vendor's number as the ceiling, not the floor, unless the contract
  specifies otherwise).
- Reproducibility: the result survives a second run with the same deck
  within ±2% Rmax. A run that passes once and fails next is not a
  pass.

### 2.2 MLPerf acceptance gate

#### 2.2.1 Which benchmark

MLPerf publishes several suites; for a new AI training pod, the right
acceptance witness is **MLPerf Training** unless the pod's contracted
workload is inference, in which case use **MLPerf Inference**. Within
MLPerf Training the standard "closed division" workloads are the ones
that have reference implementations on the contracted scale.

Pick the benchmark that most closely matches the contracted workload
class:

- Large-language-model training → `gpt3` / `llama2` reference (whichever
  is current in the live submission round).
- Image classification → `resnet50`.
- Object detection → `maskrcnn` / `retinanet`.
- Recommendation → `dlrm_dcnv2`.

The current benchmark list and reference implementations live under the
MLCommons GitHub organisation; always pull the round that matches the
submission cycle, not an older checkout.

#### 2.2.2 Build / environment

- Use the reference implementation's published container. Freeze the
  digest.
- Match the reference dataset exactly (MLPerf provides a dataset manifest
  and preprocess script per workload). An acceptance run that uses a
  *different* dataset is an internal benchmark, not an MLPerf witness.
- Configure NCCL per NVIDIA's reference submission for the SKU: this
  pins `NCCL_IB_HCA`, `NCCL_IB_GID_INDEX`, `NCCL_SOCKET_IFNAME`,
  `NCCL_ALGO`, `NCCL_NET_GDR_LEVEL`, etc. Copy from the submission tree
  and keep it under version control.

#### 2.2.3 Running

- Scale up in two steps:
  1. Reference scale (1 or 8 nodes, per the ref implementation) — proves
     the stack is correctly built.
  2. Contracted scale — the real acceptance witness.
- Log every run start/end; a job that was aborted by the user does not
  count as a result.
- Checkpoint-and-resume should be enabled; many MLPerf references do
  this by default. If the contracted workload does not resume
  idiomatically, document that limitation.

#### 2.2.4 Gate criteria

- The reference target quality is reached (for example, a specific
  evaluation accuracy at a defined epoch budget — the target is defined
  in the MLPerf Training rules for each workload). A run that under-runs
  the target quality by any margin is a fail, even if wall-clock is
  good.
- Wall-clock time-to-train is within the contracted tolerance of the
  vendor's published number for the same workload, scale, and SKU.
- At least two independent runs produce consistent time-to-train
  (±5%). Non-determinism at this stage usually traces to NCCL /
  dataloader issues rather than numerical.
- No fabric faults during the run — every switch port's counters are
  clean over the run window, no PFC pause storms (RoCE) or
  `LinkErrorRecoveryCounter` increments (IB). A record-setting MLPerf
  run with a counter incrementing on one port is a conditional pass
  with a *required* RMA follow-up.

### 2.3 Rehearsal schedule

| Step | Scale | Purpose |
|---|---|---|
| H0 | HPL on 1 node | Container, build, binding work. |
| H1 | HPL on 1 rack (≈ 8 nodes) | Intra-rack fabric and PCIe layout correct. |
| H2 | HPL on half pod | Fabric spans multiple leaves. |
| H3 | HPL at full contracted scale | Acceptance witness. |
| M0 | MLPerf ref workload at reference scale (1 or 8 nodes) | Stack build, dataset, container all correct. |
| M1 | MLPerf ref workload at ¼ or ½ contracted scale | Spans fabric tiers; catches tuning gaps. |
| M2 | MLPerf ref workload at contracted scale | Acceptance witness. |

H3 and M2 are the gates; H0–H2 and M0–M1 are rehearsals. A pod that
walks through H3 as its first HPL run routinely fails on a tunable the
rehearsal would have caught.

### 2.4 Record-keeping

Every gate attempt lands under `p5/acceptance/` in the burn-in tree
(exercise-01):

```
p5/acceptance/
├── hpl/
│   ├── HPL.dat
│   ├── HPL.out
│   ├── env.txt
│   └── run.log
├── mlperf-training/
│   ├── container.digest
│   ├── submission-config.sh
│   ├── results.json
│   └── run.log
└── decision.md          # pass / pass-with-waivers / fail, signed
```

`decision.md` names: the workload, the pass criterion, the measured
value, the baseline/reference value, the delta, the fabric counter
snapshot, the signoff list.

## 3. Validation steps

A learner's acceptance plan passes validation if a reviewer can:

1. Read it and know the exact `HPL.dat` and MLPerf container digest that
   will be used, before any run starts.
2. Find the pass/fail criterion written down as a number, not as a
   phrase like "acceptable efficiency".
3. Walk the rehearsal schedule in order and understand what each step
   proves. A plan that goes straight to H3/M2 is incomplete.
4. Point to where the run's fabric counters will be captured and how
   they are inspected after the run. Acceptance that ignores counters
   gives false green runs.
5. Point to the vendor-published or MLCommons-published reference
   number the gate is comparing against. "Our best guess" is not a
   reference.
6. Verify that the plan requires at least two consistent runs at the
   contracted scale. Single-shot acceptance is fragile.

A plan fails validation if any of:

- The pass criterion is a function of machine state only known after the
  run.
- The MLPerf reference is from an obsolete round (MLCommons revises
  benchmarks and reference quality targets each round).
- The plan uses the contracted workload itself instead of a published
  reference. That is a smoke test, not an acceptance witness.

## 4. Rubric / review checklist

| #  | Criterion                                                                                     | Weight |
| -- | --------------------------------------------------------------------------------------------- | ------ |
| R1 | HPL pass criterion is numeric (Rmax, efficiency band, residuals PASSED).                     | 15%    |
| R2 | MLPerf pass criterion is numeric (target quality + time-to-train bound).                     | 15%    |
| R3 | Rehearsal schedule has at least three scale steps ending in the acceptance scale.            | 10%    |
| R4 | Reference values cited (vendor-published for HPL, MLCommons-published for MLPerf).           | 10%    |
| R5 | Two-run reproducibility requirement is explicit, with a tolerance.                            | 10%    |
| R6 | Fabric counter snapshot is captured before, during, and after each gate run.                 | 10%    |
| R7 | Container / binary digest and `HPL.dat` / submission-config are committed before the run.    | 10%    |
| R8 | Decision artefact (`decision.md`) names roles signing and residual waivers.                   | 10%    |
| R9 | References current MLPerf round / NVIDIA-published numbers (no stale pre-round data).        | 10%    |

Pass bar: ≥ 70% total *and* R1, R2, R7 all scored. Those three together
mean the plan is actually a pass/fail gate, not an argument after the
fact.

## 5. Common mistakes

- **Treating MLPerf as a debugger.** When a run fails, the right next
  move is to walk back to burn-in phases P3 and P4, not to tune MLPerf.
  MLPerf's error surface is designed for benchmarking, not diagnosis.
- **Picking an MLPerf benchmark that does not match the contracted
  workload.** The resulting number is a PR artefact, not an acceptance
  witness. If the contract is for LLM training, the gate must be an LLM
  reference workload.
- **Comparing against a stale MLPerf round.** MLCommons revises
  reference quality targets and hyperparameters per round. Use the
  current round or the round contracted for.
- **Chasing HPL Rmax.** Acceptance asks whether the number is in-band,
  not whether it is maximal. Hour spent tuning `N`/`NB` past the vendor
  default is better spent on rehearsals.
- **One-shot acceptance.** A single HPL or MLPerf pass is noisy; the
  second run is what proves the result is reproducible on the pod, not
  a lucky warm-up.
- **Not capturing counters during the run.** A silently-flapping link
  can let MLPerf pass with a counter trending — the "pass" then
  degrades over the following weeks. Counters are part of the
  acceptance record, not an optional attachment.
- **Running without pinned NCCL env.** NCCL defaults differ across
  versions; a pass on one default and a fail on another is confusing to
  debug. Copy the env from the reference submission and version-control
  it.
- **Running MLPerf in the open division as "acceptance".** The open
  division permits hyperparameter and algorithm changes; it is not a
  comparable witness.
- **Using the real production dataset for MLPerf.** That makes the run
  an in-house benchmark; it does not compare to anything published.
  Use the MLPerf reference dataset for the gate and keep the
  production-dataset run as a separate workload witness.

## 6. References

- MLCommons — MLPerf Training benchmarks, rules, and reference
  implementations (authoritative for target quality and submission
  rules):
  <https://mlcommons.org/benchmarks/training/>
- MLCommons — MLPerf Inference benchmarks (if the contract is for an
  inference pod):
  <https://mlcommons.org/benchmarks/inference-datacenter/>
- MLCommons — Training rules document (per-round):
  <https://github.com/mlcommons/training_policies>
- MLCommons — Training reference implementations (per-round):
  <https://github.com/mlcommons/training>
- NVIDIA MLPerf submission tree (for vendor-tuned NCCL env and
  container digests):
  <https://github.com/mlcommons/training_results_v3.1/tree/main/NVIDIA>
  (replace `v3.1` with the current round)
- NVIDIA HPL benchmark container and user guide:
  <https://catalog.ngc.nvidia.com/orgs/nvidia/containers/hpc-benchmarks>
- Netlib — HPL reference implementation and `HPL.dat` tuning notes:
  <https://netlib.org/benchmark/hpl/>
- NVIDIA developer blog — HPL performance notes for GPU platforms
  (used as a reference for Rmax/Rpeak expectations):
  <https://developer.nvidia.com/blog/>
- NVIDIA NCCL User Guide — Environment Variables (needed for
  acceptance env pinning):
  <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html>

<!-- Source-policy note: the module-level approved sources (OWASP ML
Top 10, MITRE ATLAS, NIST AI RMF) govern AI system risk and do not
cover acceptance benchmarking. MLCommons (MLPerf), Netlib (HPL), and
NVIDIA's official benchmark documentation are the authoritative
sources for this topic and are used throughout. -->
