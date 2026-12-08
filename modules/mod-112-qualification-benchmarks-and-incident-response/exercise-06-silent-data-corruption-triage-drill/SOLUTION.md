# exercise-06 — Silent Data Corruption Triage Drill · Reference Solution

## 1. Solution overview

Silent Data Corruption (SDC) is the class of hardware fault in which a
computation produces a *wrong* result without any error being reported.
At scale, SDC rates rise with component count; two public studies from
Meta and Google (cited in §6) documented SDC at rates high enough to
affect production results, and framed SDC as a distinct hardware
category — not a cosmic-ray-only phenomenon. For an AI training pod SDC
hurts in three places:

- **Training loss trajectory**: a wrongly-computed gradient contaminates
  the model and the loss curve diverges hours later, with no fault log.
- **Checkpoint integrity**: a flipped bit in a parameter persists across
  the resume and keeps contaminating training.
- **Collective reduction**: an all-reduce arithmetic error produces
  different final tensors on different ranks, which breaks data-parallel
  invariants.

This drill is the triage protocol that distinguishes SDC from the more
common causes of "my training loss is weird". It covers:

- A **symptom → candidate-cause** table that stops you treating SDC as
  the default hypothesis.
- A **capture protocol** that gathers the evidence that *rules SDC in
  or out*.
- **Localisation procedures** for CPU/GPU-side SDC and for NIC/fabric
  arithmetic corruption.
- A **rubric** for grading a learner-authored SDC runbook.

### Non-goals

- Replacing hardware vendor RMA diagnostics. The output of this drill
  is "SDC suspected on <component>; here is the evidence for RMA" —
  not a root-cause identification at the die level.
- Covering model-numerics issues (bf16 overflow, loss scaling) that
  *look* like SDC but have software root causes. These are explicitly
  called out in §5 so learners do not confuse them.

## 2. Implementation

### 2.1 Symptom → candidate-cause table

| Observed symptom | Candidate causes (ordered by base rate) |
|---|---|
| Training loss diverges after N steps, no exceptions | Gradient-clipping / LR / optimiser bug; bf16 / fp16 overflow; data pipeline bug; **SDC** on one worker |
| Per-rank loss values differ after an all-reduce | Framework bug (loss computed pre-reduce); numerical non-associativity under reduced precision; **SDC** in an all-reduce path |
| Validation accuracy regresses one checkpoint-to-next, no code change | Dataset sampler change; eval harness nondeterminism; **SDC** on the training worker or checkpoint I/O path |
| Loss NaN / inf, reproducible on a specific node | Overflow with no scaling; **SDC** persistent on that node's GPU |
| Model works when a specific node is excluded | Hardware fault (SDC, bad HCA, bad NVLink) on that node |

The point is: *every* row has at least one common software cause
listed first. SDC is diagnosed by *excluding* those causes first, not
by jumping to it.

### 2.2 Capture protocol

To rule SDC in or out, the next training run must capture enough state
that SDC is observable even if it is rare.

Enable per rank:

```bash
# PyTorch anomaly detection if the suspected signal is NaN/inf.
# Costly; use only during triage.
export TORCH_ANOMALY_DETECTION=1
export TORCH_SHOW_CPP_STACKTRACES=1

# Deterministic cuDNN / CUBLAS where available. Rules out some
# non-SDC sources of across-rank divergence.
export CUBLAS_WORKSPACE_CONFIG=:4096:8
export CUDNN_DETERMINISTIC=1

# Enable per-collective checksums. PyTorch >= 2.x exposes this via
# the ProcessGroup NCCL options; alternatively a dedicated
# "shadow" all-reduce computes the same reduction redundantly on
# a sample of steps.

# DCGM diagnostic trace — short diagnostic every N steps.
# Launched from a sidecar, not inline.
```

Add a shadow computation at a sampled cadence (e.g. once per 1000
steps):

```python
# shadow_check.py (invoked inline in the training loop)
import torch.distributed as dist

def shadow_check(tensor, group=None):
    """Compute the same reduction twice; compare bit-exactly."""
    t1 = tensor.detach().clone()
    t2 = tensor.detach().clone()
    dist.all_reduce(t1, op=dist.ReduceOp.SUM, group=group)
    dist.all_reduce(t2, op=dist.ReduceOp.SUM, group=group)
    if not torch.equal(t1, t2):
        diff = (t1 - t2).abs().max().item()
        rank = dist.get_rank()
        print(f"[shadow] rank {rank} divergent allreduce; max diff = {diff}")
        return False
    return True
```

Shadow checks are not cheap; they are triage instruments, enabled
only when SDC is on the hypothesis list.

Capture per step (or per sampled step):

- Per-rank per-parameter gradient norm and the global gradient norm
  (should match across ranks after all-reduce at bit level in
  deterministic mode; a mismatch is SDC-shaped).
- Loss value per rank (should match at bit level after a loss
  all-reduce).
- A hash of a sample of the parameter tensor every K steps
  (fingerprints the parameter state so checkpoint drift is
  catchable).

Capture per node (sidecar at 30 s):

- `nvidia-smi -q -d ECC` ECC counters (corrected + uncorrected).
- `dmesg -T | grep -E 'XID|MCE|machine check|EDAC'` host events.
- `dcgmi diag -r 2` (short diagnostic) as a cron on idle windows.
- For NVLink/NVSwitch: `nvidia-smi nvlink -e` error counters, and
  on NVSwitch-capable systems the switch-side counters.
- `perfquery -x` snapshot: on the fabric side a corrupted packet
  usually bumps `PortRcvRemotePhysicalErrors` or
  `PortRcvSwitchRelayErrors`.

### 2.3 Localising SDC

Once the capture shows a signal, localise.

**Across-run reproducibility test**

- Re-run the same job with `CUDNN_DETERMINISTIC=1` and the same seed.
  If the per-step loss is bit-for-bit reproducible on run 2 but
  diverges on run 3, the fault is non-deterministic — SDC behaves
  this way.
- Re-run with a *subset* of nodes. If the signal disappears with
  node X removed, suspect node X.

**Node-level isolation**

Candidate component order (most likely source first for compute SDC):

1. **GPU / HBM**: compare `nvidia-smi -q -d ECC` uncorrected counters
   before and after the run; a non-zero uncorrected count is a hard
   fail even without SDC. Run `dcgmi diag -r 4` (long diagnostic);
   its fp32/fp16 GEMM self-tests exercise the compute units that are
   the most likely SDC source.
2. **NVLink**: `nvidia-smi nvlink -e` for CRC errors, replay counts.
3. **Host memory**: `edac-util -r` for ECC counters. Rising counts
   are ECC-correctable; silent fault means EDAC is quiet and the
   fault is below the detection bar.
4. **CPU**: run `stress-ng --cpu 0 --cpu-method matrixprod -t 1h`
   twice and bit-compare the outputs; mismatch is CPU-side SDC.
5. **PCIe**: `dmesg | grep AER` for errored AER events; replay rate.

**Fabric-level isolation**

Fabric SDC manifests as a reduction result that depends on *which
path* the collective takes. To test:

- Pin `NCCL_IB_HCA` to one HCA at a time for the suspect node and
  re-run the shadow check. If the signal appears only when HCA
  mlx5_N is in the ring, that HCA / transceiver / cable is the
  suspect.
- Check `PortRcvRemotePhysicalErrors` deltas on both ends of the
  suspect link.
- If the fabric is RoCE and ECN or FEC is misconfigured, bit errors
  can escape upper-layer CRC in rare paths; confirm FEC is enabled
  on both ends (`ethtool --show-fec`).

**NVSwitch / SHARP-reduction isolation**

On NVSwitch-equipped or SHARP-capable fabrics, in-fabric reductions
run on switch ASICs; an SDC there affects every collective that
touches the aggregation tree.

- Disable in-fabric reductions temporarily (`NCCL_SHARP_DISABLE=1`
  or equivalent) and re-run the shadow check. If the signal
  disappears without SHARP, suspect the aggregator.
- On an NVSwitch pod, compare the result of a GPU-only ring
  all-reduce (`NCCL_ALGO=Ring`, no SHARP) against the normal path;
  disagreement with the same inputs localises to the aggregation
  silicon.

### 2.4 Checkpoint integrity

A separate concern: a checkpoint contaminated by SDC survives resume
and keeps contaminating training. The runbook must:

- Compute a content hash of every checkpoint parameter tensor at
  save time; store the hash in a sidecar manifest.
- On load, recompute the hash and verify against the manifest; load
  from the previous checkpoint on mismatch.
- Keep K ≥ 3 checkpoints, not just the latest, so a contaminated
  checkpoint can be rolled back past.

### 2.5 Exit criteria for the triage

Each triage concludes with one of:

- **Ruled out.** Software cause identified and fixed; shadow checks
  stay clean; the symptom does not recur in N re-runs.
- **Ruled in.** A component has been isolated. The next step is
  vendor RMA with the evidence pack (ECC counter deltas, dcgmi
  logs, dmesg, shadow-check mismatches with step and rank).
- **Inconclusive.** Fault not reproduced in M attempts; the runbook
  specifies the M (usually 3–5), after which the ticket is closed
  with "watch" and the sidecar remains enabled on the suspect node.

Unlimited open triage tickets are the second-worst outcome; the first
is closing an SDC ticket as "not reproduced" without the "watch"
instrumentation remaining in place.

## 3. Validation steps

- **Dry-run** the runbook against a *healthy* cluster. Shadow checks
  pass, ECC counters flat, dcgmi diag green. Record these readings as
  the per-cluster baseline; a triage without a baseline cannot tell a
  slow burn from a normal fluctuation.
- **Deterministic reproducibility.** Run the training workload with
  `CUDNN_DETERMINISTIC=1` on two independent runs and confirm per-step
  loss is bit-identical. A workload that is non-deterministic *without*
  SDC will mask SDC when it arrives; this must be fixed in the
  framework config before the runbook is usable.
- **Fault injection.** On a lab cluster, inject a single-bit flip into
  a gradient tensor on one rank at step N (a few lines of code during
  training). Confirm:
  - The shadow check in §2.2 detects it.
  - The runbook routes to the "across-run reproducibility" step and,
    because the fault is injected deterministically, identifies the
    specific rank.
- **Manifest round-trip.** Save a checkpoint with the manifest hashing
  described in §2.4; corrupt one byte in the checkpoint; confirm the
  load-time verification rejects it and rolls back.
- **No-SDC baseline comparison.** Dcgmi diag `-r 4` on every node on
  a quarterly schedule; store the output; a drift (e.g., a GEMM
  self-test failing on a node that used to pass) is a leading
  indicator.

## 4. Rubric / review checklist

| Criterion | Weight | Pass bar |
|---|---|---|
| Symptom → candidate-cause table lists software causes before SDC | 10% | SDC is never the only hypothesis for a symptom. |
| Capture protocol enables ECC, dmesg, dcgmi, and shadow checks | 15% | All four are explicitly configured. |
| Shadow-check implementation is included and bit-compares results | 10% | `torch.equal` or equivalent; no FP-tolerance. |
| Determinism knobs set during triage (`CUDNN_DETERMINISTIC`, etc.) | 10% | Run reproducibility is a precondition for localisation. |
| Localisation procedure covers GPU, NVLink, host RAM, CPU, PCIe | 10% | Each component has a specific test. |
| Fabric-side SDC path covered (per-HCA pinning, `PortRcvRemotePhysicalErrors`) | 10% | Not just host-side. |
| Aggregator-side path (SHARP / NVSwitch) covered | 5% | Explicit disable-and-retry instruction. |
| Checkpoint-integrity hashing + verify + rollback included | 10% | Manifest schema stated. |
| Exit criteria named (ruled in / out / inconclusive) | 10% | "Watch" instrumentation is mandatory on inconclusive. |
| References cite the public SDC literature (Meta, Google) and vendor diagnostics | 10% | Links present. |

Pass bar: ≥ 70% total *and* capture protocol + localisation both
scored. A runbook that cannot localise is a hypothesis generator, not
a triage.

## 5. Common mistakes

- **Diagnosing SDC as the first hypothesis.** Even in Meta's reported
  fleet-wide numbers, SDC is not the dominant cause of "weird
  training". Framework and numerics bugs still win on base rate. The
  table in §2.1 enforces this order.
- **Running shadow checks with FP tolerance.** Reductions in bf16 or
  fp16 are not associative, so order-dependent runs disagree at
  low-order bits; that is not SDC. Shadow checks must compare two
  reductions in the *same* order and expect bit-identical results.
- **Ignoring determinism knobs.** Without `CUDNN_DETERMINISTIC=1` and
  friends, every run differs from every other run, and SDC is
  unprovable.
- **Counting corrected ECC as SDC.** Corrected ECC is the ECC system
  *working*. Uncorrected ECC is a fault. SDC by definition is the
  case where ECC did not catch it, so ECC counters are *leading*
  indicators, not the fault signal itself.
- **Hashing checkpoints with timestamps included.** Any non-tensor
  field in the manifest that changes across saves (timestamps,
  wall-clock, step counter) breaks the check. Hash only the
  parameter tensors in a defined order.
- **Not pinning to a specific node set for repro.** If the slow /
  divergent rank migrates across reruns, the suspect component
  migrates with it. Pin the node set before the next three repro
  attempts.
- **Using `dcgmi diag -r 1` as the hardware check.** `-r 1` is a
  quick sanity test; the GEMM self-tests that exercise the actual
  compute units are in `-r 3`/`-r 4`.
- **Treating "not reproduced in 3 attempts" as a closed ticket.**
  SDC rates per component are low; three negatives are not a strong
  signal. Keep the sidecar on and recheck when the suspect node is
  scheduled again.
- **Ignoring SHARP / NVSwitch as a candidate.** In-fabric
  aggregation silicon is a real SDC surface and the one most likely
  to affect every workload simultaneously; a runbook that only
  looks host-side misses it.

## 6. References

- Dixit et al., Meta (Facebook), "Silent Data Corruptions at Scale",
  2021 (public introduction of fleet-level SDC rates and detection
  approaches):
  <https://arxiv.org/abs/2102.11245>
- Hochschild et al., Google, "Cores that don't count", HotOS 2021
  (parallel paper on SDC in Google fleets):
  <https://research.google/pubs/cores-that-dont-count/>
- NVIDIA DCGM — diagnostics (`dcgmi diag -r 1..4`):
  <https://docs.nvidia.com/datacenter/dcgm/latest/user-guide/dcgm-diagnostics.html>
- NVIDIA DCGM — fields reference (ECC + XID + GPU health fields used
  by the sidecar):
  <https://docs.nvidia.com/datacenter/dcgm/latest/dcgm-api/dcgm-api-field-ids.html>
- NVIDIA driver XID reference (XID messages cited in §2.2):
  <https://docs.nvidia.com/deploy/xid-errors/>
- NVIDIA NVLink / NVSwitch user guide (link error counters cited in
  §2.3):
  <https://docs.nvidia.com/datacenter/tesla/pdf/NVIDIA_NVLink_Fabric_User_Guide.pdf>
- NVIDIA NCCL User Guide — Environment Variables (`NCCL_SHARP_DISABLE`,
  `NCCL_ALGO`, `NCCL_IB_HCA`) used in §2.3:
  <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html>
- NVIDIA / Mellanox OFED command reference (`perfquery` counters
  used in §2.3):
  <https://docs.nvidia.com/networking/display/mlnxofedv23010508/ofed+command+reference>
- PyTorch distributed — determinism APIs used in §2.2:
  <https://docs.pytorch.org/docs/stable/notes/randomness.html>
- Linux EDAC documentation (`edac-util` for host-memory ECC):
  <https://www.kernel.org/doc/html/latest/driver-api/edac.html>

<!-- Source-policy note: the module-level approved sources (OWASP ML
Top 10, MITRE ATLAS, NIST AI RMF) govern AI system risk and do not
cover silent-data-corruption diagnostics. Published research papers
(Meta and Google) and NVIDIA / Linux-kernel official documentation
are the authoritative sources for this topic and are used throughout. -->
