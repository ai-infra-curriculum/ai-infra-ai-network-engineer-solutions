# exercise-04: Checkpoint and Dataset Bandwidth Budget — Solution

## 1. Solution overview

A fabric engineer owes the training team two numbers: how much
sustained read bandwidth the dataset side must provide to keep GPUs
fed, and how much sustained write bandwidth the checkpoint side must
absorb inside the stall budget the trainer allocates. Both must
coexist with collective traffic on the same fabric (or justify a
dedicated storage fabric).

This exercise builds a first-principles bandwidth budget for a
single training job, maps it back to per-node and per-link limits, and
produces a go/no-go against a specific hardware plan. The solution
walks the math on a worked reference cluster and then shows how to
re-run it for the learner's own case.

## 2. Implementation

### 2.1 Reference training-job parameters

The worked example uses a mid-size dense-transformer training job
because it exposes every term in the budget. The learner is expected to
substitute their own job's numbers; the shape of the math does not
change.

| Symbol | Meaning | Reference value |
| --- | --- | --- |
| `P` | Model parameters | 70 B |
| `N_gpu` | GPUs in the job | 512 |
| `N_node` | Nodes in the job (8 GPUs / node) | 64 |
| `B_global` | Global batch size (tokens) | 4 M tokens / step |
| `T_step` | Wall-clock per step | 10 s |
| `L` | Avg tokens per sample | 2048 |
| `R_shard` | Sharding of dataset per DP rank | per-rank shard |
| `C_freq` | Checkpoint frequency | every 30 min |
| `C_stall` | Max tolerable checkpoint stall | 60 s |
| `P_bytes` | Bytes per param in checkpoint | 4 (fp32 weight) + 8 (fp32 Adam m,v) = 12 if full; 2 (bf16) + 4 (fp32 weight master) + 8 (optimizer) = 14 for mixed-precision. Use 14. |
| `R_dup` | Replicas of the checkpoint on storage | 1 (parallel-FS striping assumed, no app-level duplicate) |

All numeric values below are *for this reference setup*. Re-run the
derivation with the learner's own values to grade their case.

### 2.2 Dataset-read bandwidth

Dataset reads happen in the dataloader; the dominant term is "per step,
each DP rank reads its share of the global batch." Because tokens are
pre-tokenised (common for large transformer training), the on-disk
per-token cost is `~2 bytes` (int16 token id) plus any
masks/positions — call it `D_tok = 4 bytes` as a conservative total.

Aggregate dataset throughput the job needs:

```
R_dataset = B_global * D_tok / T_step
          = 4e6 tokens * 4 B / 10 s
          = 1.6e6 B/s
          ≈ 1.6 MB/s
```

Two caveats:

- This is the *steady-state* number at the end of the dataloader.
  Dataloader workers usually pre-fetch several steps, so the peak in
  any one second can be 4–8× this value.
- If the job trains on uncompressed images (vision pretraining, video,
  multimodal), replace `D_tok` with the raw sample size (e.g.,
  `~150 kB` for a decoded ImageNet image, `~3 MB` for a short video
  clip) and the number dominates everything else.

For the reference text-pretraining case, dataset read is effectively
free from a fabric standpoint and the budget collapses to
*checkpointing*. Flag that to the trainer and continue.

### 2.3 Checkpoint-write bandwidth — single-replica write

Checkpoint size:

```
S_ckpt = P * P_bytes
       = 70e9 * 14 B
       = 9.8e11 B
       ≈ 980 GB
```

With no sharding of optimizer state (ZeRO-0, DeepSpeed stage 0), every
rank writes its full view of the model. With ZeRO-1/2/3, Megatron, or
FSDP the state is partitioned across DP ranks, so the *per-rank* bytes
drops by the DP degree. Assume ZeRO-1 across DP=64 ranks (8 nodes ×
8 GPUs / tensor-parallel group of 8 = DP 64):

```
S_per_rank = S_ckpt / DP
           = 980 GB / 64
           = 15.3 GB / rank
```

Per node (8 ranks on 8 GPUs, usually funnelled through a single node's
NICs for a DFS write):

```
S_per_node = S_per_rank * ranks_per_node
           = 15.3 GB * 8
           = 122.5 GB / node
```

Required write bandwidth per node to finish inside the 60 s stall
budget:

```
BW_per_node = S_per_node / C_stall
            = 122.5 GB / 60 s
            = 2.04 GB/s per node
            ≈ 16.3 Gb/s per node
```

Cluster-aggregate write bandwidth the parallel FS must sustain in
parallel:

```
BW_cluster = S_ckpt / C_stall
           = 980 GB / 60 s
           ≈ 16.3 GB/s = 131 Gb/s
```

### 2.4 Checkpoint read (restart) bandwidth

Checkpoint reads happen at job restart and must complete fast enough
that scheduler re-queue time dominates, not storage. A conventional
rule of thumb used in practice is *equal to or better than* the write
budget — i.e., on the reference example, the FS must be able to feed
every node 2+ GB/s on read. Parallel filesystems usually read faster
than they write, so the write budget is the binding constraint in most
cases; still, if the FS is replicated with a write-ack-before-replicate
policy, read-back can be slower than write.

<!-- Note: "restart bandwidth ≥ write bandwidth" is practitioner
lore rather than a formally published rule. Treat it as a planning
heuristic, not a specification. -->

### 2.5 Checkpoint shape variants

| Trainer feature | Effect on budget |
| --- | --- |
| ZeRO / FSDP / Megatron sharding | Divides per-rank write by the sharding degree; cluster total unchanged. |
| Async checkpoint (e.g., host-memory staging + background flush) | Replaces `C_stall` with the *host-memory copy* time. Fabric BW budget is *relaxed* (minutes, not 60 s) but the host RAM must hold one checkpoint copy. |
| In-memory peer-replica checkpoint (Gemini-style peer backups) | Converts write BW into *fabric east-west* BW, loading the compute fabric instead of the storage fabric. Bookkeep separately. |
| Compression | Reduces `P_bytes` by ~1.5× for weights (fp16 → bf16 is lossless in this sense; lossless bitpacking saves less). Don't assume compression. |
| Replicas on storage (`R_dup > 1`) | Multiplies `BW_cluster` by `R_dup`, usually cluster-side (replication under the FS, not the trainer). |

### 2.6 Mapping to the fabric

Per-node write of 2 GB/s is 16 Gb/s. For nodes with dual 400 GbE
or dual NDR IB (400 Gb/s per port), this is < 5 % of one HCA port and
will not bottleneck a dedicated storage HCA.

However, if storage shares a rail with collectives, 16 Gb/s during
checkpoint co-exists with (typically) ~200–350 Gb/s of AllReduce
during the same window. Even at 5 % of line rate, the storage flow
can:

- occupy the incast victim port at the storage server if many nodes
  write to the same leaf,
- consume ECN / PFC quota on the storage priority if it is not
  isolated, and
- push tail latency into the collective enough to add 1–3 % to step
  time.

The learner's deliverable must therefore name the fabric link whose
per-link budget is *tightest*. For the reference example it is **not**
the compute-side HCA; it is the leaf-to-spine or MDS/OSS ingress port
that serves many clients simultaneously.

### 2.7 Worked summary table

| Quantity | Value |
| --- | --- |
| Dataset read, steady-state | ~1.6 MB/s aggregate (text pretraining) |
| Dataset read, peak (prefetch) | ~12 MB/s aggregate |
| Checkpoint size | 980 GB |
| Required cluster write BW | 131 Gb/s aggregate |
| Required per-node write BW | 16.3 Gb/s |
| Storage link headroom on 400G NIC | ~96 % (storage fabric alone) |
| Storage link headroom sharing with 300G of NCCL | ~21 % → yellow |

Decision: storage can share the compute fabric for this workload only
if (a) it rides a separate traffic class (PFC prio on RoCEv2 / SL/VL
on IB), *and* (b) incast at the MDS/OSS ingress is handled by
multi-port / multi-rail storage servers.

## 3. Validation steps

1. Learner produces a budget worksheet (spreadsheet or Markdown table)
   with every variable in §2.1 explicitly named for their own job.
2. Shows the derivation of `S_ckpt`, per-rank, per-node, aggregate.
3. Produces the required per-node and aggregate write BW.
4. Maps that BW to specific links: HCA port, leaf → spine, MDS/OSS
   ingress, backend media (NVMe, QLC, etc.).
5. Identifies the *first* link that runs out of budget.
6. States the fabric-side mitigation (QoS isolation, dedicated storage
   fabric, async checkpointing, ZeRO sharding, LNet router scale-out,
   NFS `nconnect`, more OSS nodes, and so on) and the compute-side
   mitigation (shorter `C_stall`, less frequent checkpoints) separately.
7. If possible, runs a measurement: a single `dd`/`fio`-based write
   simulating checkpoint shape (write-once, `bs=1M`, `iodepth=16`,
   multi-process, one process per rank) and reports the achieved BW vs
   the required BW.

## 4. Rubric / review checklist

| # | Criterion | Weight |
| - | --- | --- |
| R1 | Budget variables are enumerated, not hard-coded. | 10% |
| R2 | Checkpoint size derivation is correct for the trainer's actual precision (fp32 / bf16 / fp16 / mixed, and optimizer state). | 20% |
| R3 | Per-node BW and aggregate BW are both reported. | 15% |
| R4 | Bottleneck link is identified by name (NIC port / leaf → spine / server ingress / backend media). | 20% |
| R5 | Fabric-side and compute-side mitigations are listed separately. | 15% |
| R6 | At least one measurement is attached (any valid storage benchmark, scaled to a single checkpoint shape). | 10% |
| R7 | The dataset read term is computed (even if trivially small) rather than ignored. | 5% |
| R8 | Write-up names the trainer assumption (ZeRO degree, async, replicas) explicitly. | 5% |

Pass bar: ≥ 70% total *and* R2, R4 scored.

## 5. Common mistakes

- Computing checkpoint size as `params * 2 bytes` for bf16 training.
  That misses optimizer state (Adam m, v) and the fp32 master-weight
  copy, which dominates the on-disk bytes by ~6×.
- Treating "per-node" and "per-rank" as the same number. On an 8-GPU
  node sharing one NIC, per-node BW is 8× per-rank for an unsharded
  checkpoint.
- Forgetting the stall budget. "16 Gb/s" is only correct if the
  trainer tolerates a 60 s stall; for a 10 s stall, multiply by six.
- Assuming the NIC port's wire-rate = usable write BW. Storage protocol
  overhead (RPC framing, filesystem metadata, replication) can halve
  the usable rate. Measurement in step 7 catches this.
- Budgeting on the compute-side link only. The server-side ingress is
  the usual bottleneck because every node's write converges there.
- Claiming headroom "against 400G NIC" without accounting for shared
  collective traffic on the same link.
- Ignoring async vs sync checkpoint. If the trainer stages to host RAM
  first, the stall budget is 2–3 s (just the copy), and the fabric
  budget is loose (minutes).

## 6. References

- NVIDIA NeMo & Megatron-LM checkpointing docs (sharded / optimizer
  state layout): <https://docs.nvidia.com/nemo-framework/user-guide/latest/>
  and <https://github.com/NVIDIA/Megatron-LM>
- PyTorch `torch.distributed.checkpoint` (DCP) documentation —
  sharded checkpoint on-disk layout:
  <https://pytorch.org/docs/stable/distributed.checkpoint.html>
- DeepSpeed ZeRO family, "Optimizer State and Gradient Partitioning"
  paper and docs: <https://www.deepspeed.ai/>
- Linux `fio` user guide: <https://fio.readthedocs.io/en/latest/>
- `dd`, `ior`, `mdtest` — the three standard storage microbenchmarks:
  <https://ior.readthedocs.io/en/latest/>
- Lustre Operations Manual, "Striping and I/O Options" (for
  bandwidth-per-OST planning): <https://doc.lustre.org/lustre_manual.xhtml>

<!-- Source-policy note: the role-level approved sources (OWASP ML Top
10, MITRE ATLAS, NIST AI RMF) do not substantively cover storage
bandwidth budgeting. Framework and FS documentation above are the
primary sources. -->
