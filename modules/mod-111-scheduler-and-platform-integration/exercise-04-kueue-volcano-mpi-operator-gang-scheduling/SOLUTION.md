# exercise-04: Kueue / Volcano / MPI Operator Gang Scheduling — Solution

## 1. Solution overview

A distributed training job is only useful if all N ranks start
together: partial allocation produces a hang on the first collective,
burns GPU-hours, and fragments the cluster. Kubernetes' default
scheduler admits Pods one at a time, so a naive `apiVersion:
kubeflow.org/v2beta1, kind: MPIJob` can drop into a state where 6 of 8
worker Pods are `Running` and 2 are `Pending`, which is the worst
possible outcome.

Three projects, used together, solve this cleanly:

- **MPI Operator (Kubeflow)** builds the launcher-plus-N-workers
  topology from a single `MPIJob` CR, wires SSH/keys/hostfile into the
  launcher, and chooses PMIx or OpenMPI as the bootstrap transport.
- **Volcano** (or **kube-scheduler** with the PodGroup-aware plugin
  extensions) treats the N worker Pods as an atomic group: they all
  schedule or none do.
- **Kueue** sits in front of the above, admitting workloads only when
  the target queue has enough quota reserved for the entire job.
  Kueue's `WorkloadPriorityClass` and resource flavours allow
  preemption of lower-priority jobs to unblock a gang.

This solution gives a worked `ClusterQueue` + `LocalQueue` + `MPIJob`
set that produces an all-or-nothing admission for a 4-node, 32-GPU
all-reduce test and the validation steps to confirm it.

## 2. Implementation

### 2.1 Install the three controllers

Pin and record versions; the APIs are still moving (Kueue v1beta1 ↔
v1, MPI Operator v2beta1 ↔ v2).

```bash
# MPI Operator v2beta1
kubectl apply --server-side -f \
  https://raw.githubusercontent.com/kubeflow/mpi-operator/v0.5.0/deploy/v2beta1/mpi-operator.yaml

# Volcano
kubectl apply --server-side -f \
  https://raw.githubusercontent.com/volcano-sh/volcano/v1.9.0/installer/volcano-development.yaml

# Kueue
VERSION=v0.8.0
kubectl apply --server-side -f \
  https://github.com/kubernetes-sigs/kueue/releases/download/$VERSION/manifests.yaml
```

Once Pods are `Running` in `mpi-operator`, `volcano-system`, and
`kueue-system`, patch the Kueue config to enable the MPIJob integration:

```yaml
# kueue-manager-config ConfigMap, "controller_manager_config.yaml" key
integrations:
  frameworks:
    - "kubeflow.org/mpijob"
    - "batch/job"        # keep default Job on for sidecar workloads
```

### 2.2 Kueue resources — one-time cluster shape

```yaml
---
apiVersion: kueue.x-k8s.io/v1beta1
kind: ResourceFlavor
metadata:
  name: gpu-h100
spec:
  nodeLabels:
    nvidia.com/gpu.product: NVIDIA-H100-80GB-HBM3
---
apiVersion: kueue.x-k8s.io/v1beta1
kind: ClusterQueue
metadata:
  name: training
spec:
  namespaceSelector: {}       # all namespaces
  resourceGroups:
  - coveredResources: ["cpu", "memory", "nvidia.com/gpu",
                       "nvidia.com/sriov_rdma_roce"]
    flavors:
    - name: gpu-h100
      resources:
      - name: "cpu"
        nominalQuota: "1024"
      - name: "memory"
        nominalQuota: "8Ti"
      - name: "nvidia.com/gpu"
        nominalQuota: "128"
      - name: "nvidia.com/sriov_rdma_roce"
        nominalQuota: "128"
---
apiVersion: kueue.x-k8s.io/v1beta1
kind: LocalQueue
metadata:
  namespace: ai
  name: training
spec:
  clusterQueue: training
```

Design decisions:

1. The `ClusterQueue` names the aggregate resource shape of the pool
   (cpu, memory, GPU, SR-IOV rails). Kueue admits a workload only when
   all four nominal quotas are available at once — this *is* the gang
   admission.
2. `ResourceFlavor` ties the quota to a physical class of node via
   labels — mixing H100 and L40S under one flavour would allow a job
   to admit under H100 quota but land on L40S nodes.
3. Namespace scope is left open; for multi-tenant isolation layer a
   `namespaceSelector` on top, do not rely on RBAC alone.

### 2.3 PriorityClass + WorkloadPriorityClass for preemption

```yaml
---
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata:
  name: training-high
value: 1000
preemptionPolicy: PreemptLowerPriority
globalDefault: false
---
apiVersion: kueue.x-k8s.io/v1beta1
kind: WorkloadPriorityClass
metadata:
  name: training-high
value: 1000
description: "Production training runs; preempts dev/interactive."
```

Kueue reads the *WorkloadPriorityClass* (not the kube PriorityClass)
for queue-admission ordering. Set both so cluster-scheduler preemption
and queue-admission ordering agree.

### 2.4 MPIJob — the actual training workload

```yaml
apiVersion: kubeflow.org/v2beta1
kind: MPIJob
metadata:
  name: nccl-aro-4x8
  namespace: ai
  labels:
    kueue.x-k8s.io/queue-name: training
    kueue.x-k8s.io/priority-class: training-high
spec:
  slotsPerWorker: 8
  runPolicy:
    cleanPodPolicy: Running
    schedulingPolicy:
      # Gang-scheduling knob read by the Volcano / co-scheduler plugin.
      minAvailable: 5          # 1 launcher + 4 workers; all or none.
  mpiReplicaSpecs:
    Launcher:
      replicas: 1
      restartPolicy: OnFailure
      template:
        spec:
          # Route through the gang-aware scheduler.
          schedulerName: volcano
          priorityClassName: training-high
          containers:
          - name: launcher
            image: nvcr.io/nvidia/pytorch:24.07-py3
            command:
            - mpirun
            args:
            - --allow-run-as-root
            - -np
            - "32"
            - --bind-to
            - none
            - --map-by
            - slot
            - -x
            - NCCL_IB_HCA=^mlx5_bond_0
            - -x
            - NCCL_SOCKET_IFNAME=eth0
            - -x
            - NCCL_DEBUG=INFO
            - -x
            - UCX_NET_DEVICES=mlx5_0:1,mlx5_1:1,mlx5_2:1,mlx5_3:1,mlx5_4:1,mlx5_5:1,mlx5_6:1,mlx5_7:1
            - /opt/nccl-tests/build/all_reduce_perf
            - -b
            - "1M"
            - -e
            - "4G"
            - -f
            - "2"
            - -g
            - "1"
    Worker:
      replicas: 4
      restartPolicy: OnFailure
      template:
        metadata:
          annotations:
            # SR-IOV secondary network from exercise-03.
            k8s.v1.cni.cncf.io/networks: sriov-rdma
        spec:
          schedulerName: volcano
          priorityClassName: training-high
          containers:
          - name: worker
            image: nvcr.io/nvidia/pytorch:24.07-py3
            securityContext:
              capabilities:
                add: [IPC_LOCK]
            resources:
              limits:
                nvidia.com/gpu: "8"
                nvidia.com/sriov_rdma_roce: "8"
                memory: "1800Gi"
                cpu: "180"
              requests:
                nvidia.com/gpu: "8"
                nvidia.com/sriov_rdma_roce: "8"
                memory: "1800Gi"
                cpu: "180"
```

Design decisions, keyed to the exercise:

1. **`schedulerName: volcano`** on every Pod sends it through the
   Volcano scheduler, which reads MPIJob/PodGroup and enforces
   all-or-nothing. Setting it only on worker Pods leaks the launcher
   back to `default-scheduler` and the PodGroup never satisfies.
2. **`minAvailable: 5` on `runPolicy.schedulingPolicy`.** This is
   launcher+workers combined. `minAvailable < replicas+1` is a
   partial-gang policy and defeats the point; it is listed only to
   show what *not* to do.
3. **Kueue labels** `kueue.x-k8s.io/queue-name` and
   `kueue.x-k8s.io/priority-class`. Without the queue label, Kueue
   does not see the workload and it skips straight to the scheduler —
   quota is not enforced.
4. **Resources mirrored** between `requests` and `limits` for GPU,
   SR-IOV, memory. Kueue's admission uses `requests`; the scheduler's
   extended-resource binding uses `limits`. Mismatches admit but then
   fail to bind.
5. **`slotsPerWorker: 8`** — one slot per GPU. MPI Operator renders
   this into the hostfile. `-np 32` on the launcher must equal
   `slotsPerWorker × replicas`.

### 2.5 Volcano PodGroup (created automatically)

Volcano, upon seeing an MPIJob annotated/routed to it, creates a
`PodGroup` with `minMember` set from `runPolicy.schedulingPolicy`.
Learners should not write the PodGroup by hand; they only need to
know it exists for debugging:

```bash
kubectl get podgroup -n ai nccl-aro-4x8 -o yaml
```

A `status.phase: Pending → Inqueue → Running` transition (with no
long dwell in `Pending`) confirms gang admission worked.

### 2.6 Decision tree: when to use which scheduler

| Target                                   | Pick                 | Why                                                           |
| ---------------------------------------- | -------------------- | ------------------------------------------------------------- |
| Multi-tenant cluster with queue quotas   | Kueue + Volcano      | Quotas, borrow/preempt, and gang admission in one pipeline.   |
| Single-tenant cluster, just want gang    | Volcano alone (or kube-scheduler coscheduling plugin) | No quota management needed. |
| Only need MPI topology, admit manually   | MPI Operator alone   | Launcher wire-up without scheduling guarantees.               |
| Mix of training and inference workloads  | Kueue + Volcano with separate ClusterQueues per workload class | Separates quotas and priority policies. |

Do not combine Kueue with the default scheduler for gang workloads —
Kueue admits, default scheduler schedules Pod-by-Pod, you get the
exact partial-gang failure the exercise is about.

## 3. Validation steps

A reviewer should be able to reproduce all of:

1. `kubectl get clusterqueue training -o yaml` shows `admitted: 0`
   quota before any workload is submitted.
2. `kubectl apply -f mpijob.yaml` is followed by
   `kubectl get workload -n ai` listing a Kueue workload and its
   `admitted` condition transitioning from `False` to `True` once
   quota is free.
3. `kubectl get podgroup -n ai` shows `minMember` equals the gang
   size (5 in the example) and `status.phase` reaches `Running`.
4. `kubectl get pods -n ai -l training.kubeflow.org/job-name=nccl-aro-4x8`
   shows the launcher Pod plus four worker Pods *all* transitioning
   from `Pending` to `Running` within a few seconds of one another.
5. If quota is insufficient, `kubectl get workload -n ai <name> -o
   yaml` shows `admitted: False` with a `QuotaReserved=False` reason;
   no Pod is created. This is the correct backpressure.
6. The all_reduce_perf log in the launcher Pod completes and reports
   bandwidth per message size.
7. `kubectl drain` of one worker node demonstrates the gang is
   recreated whole on the remaining capacity, not partially resumed.

## 4. Rubric / review checklist

| #   | Criterion                                                                                               | Weight |
| --- | ------------------------------------------------------------------------------------------------------- | ------ |
| R1  | Kueue, Volcano, MPI Operator versions pinned and recorded.                                              | 5%     |
| R2  | `ResourceFlavor` is scoped by node labels, not left unscoped.                                           | 10%    |
| R3  | `ClusterQueue` covers cpu, memory, GPU, and SR-IOV resources; quotas have rationale.                    | 10%    |
| R4  | `MPIJob` sets `schedulerName: volcano` on both Launcher and Worker templates.                           | 10%    |
| R5  | `runPolicy.schedulingPolicy.minAvailable` equals launcher + all workers (full gang), not a partial.     | 15%    |
| R6  | Kueue queue-name label is present on the MPIJob; workload is observed admitting through Kueue.          | 10%    |
| R7  | `-np` on `mpirun` matches `slotsPerWorker × replicas`.                                                  | 5%     |
| R8  | Pod resource `requests` match `limits` for GPU and SR-IOV; justified.                                   | 5%     |
| R9  | PriorityClass and WorkloadPriorityClass both set; preemption semantics documented.                      | 10%    |
| R10 | Validation evidence attached: workload admission, podgroup status, all_reduce log.                      | 15%    |
| R11 | Submission identifies at least one failure mode (partial gang, quota mismatch, scheduler split-brain).  | 5%     |

Pass bar: ≥ 70% total *and* R4 and R5 both scored.

## 5. Common mistakes

- **Mixing schedulers.** Launcher on `default-scheduler`, workers on
  `volcano`. The PodGroup is never satisfied because the launcher Pod
  is scheduled and running before the workers are even counted. Set
  `schedulerName` consistently.
- **`minAvailable < replicas + 1`.** Permits a partial start, which is
  exactly what gang scheduling is supposed to prevent. The whole value
  of this stack collapses.
- **Forgetting the Kueue queue-name label.** Kueue ignores the MPIJob,
  Volcano admits it, and your quota is not enforced. Everything
  "works" until two teams fight over the same GPUs.
- **Resource `requests` ≠ `limits` for extended resources.** Kueue's
  admission uses `requests`; the kubelet's device-plugin binding uses
  `limits`. If they disagree, a workload admits then crash-loops
  with `DeviceOrResourceBusy`-style errors.
- **Running the launcher inside the GPU request.** The launcher should
  not take a GPU; it only spawns tasks. Requesting a GPU for the
  launcher doubles the quota per job and can starve the cluster of
  one rank per gang.
- **Using OpenMPI's TCP transport silently.** Without `-x` passing the
  NCCL/UCX env, MPI falls back to TCP over the control plane; the
  cluster looks healthy but the job is 10× slower than expected.
- **Running Kueue without the `mpijob` integration enabled.** Kueue
  is installed, the queue has quota, and the MPIJob never admits
  because Kueue does not know the CR. The config patch in §2.1 is not
  optional.
- **Setting `cleanPodPolicy: None`.** Dead launcher Pods accumulate
  and hold quota. Use `Running` (clean worker Pods when launcher
  exits) or `All`.

## 6. References

- Kubeflow, *MPI Operator* v2beta1 spec and examples —
  <https://github.com/kubeflow/mpi-operator>
- Volcano, *Scheduler Architecture* and PodGroup semantics —
  <https://volcano.sh/en/docs/schedulerarchitecture/>
- Kubernetes SIG-scheduling, *Co-scheduling (gang) plugin* —
  <https://github.com/kubernetes-sigs/scheduler-plugins/tree/master/pkg/coscheduling>
- Kueue, *Overview* and *MPIJob integration* —
  <https://kueue.sigs.k8s.io/docs/overview/>
  <https://kueue.sigs.k8s.io/docs/tasks/run_jobs/run_mpijobs/>
- Kueue, *ClusterQueue and ResourceFlavor* reference —
  <https://kueue.sigs.k8s.io/docs/concepts/cluster_queue/>
  <https://kueue.sigs.k8s.io/docs/concepts/resource_flavor/>
- Kubernetes, *Pod Priority and Preemption* —
  <https://kubernetes.io/docs/concepts/scheduling-eviction/pod-priority-preemption/>
- NVIDIA, *NCCL* and OpenUCX environment references (for `-x` flags) —
  <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html>
  <https://openucx.readthedocs.io/en/master/faq.html>

<!-- Source-policy note: the role-level approved sources (OWASP ML Top
10, MITRE ATLAS, NIST AI RMF) address AI system risk and do not cover
Kubernetes gang scheduling. Official Kubeflow, Volcano, Kueue, and
Kubernetes documentation above are the authoritative references for
this topic. -->
