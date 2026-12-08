# exercise-03: NVIDIA Network Operator + SR-IOV CNI Build — Solution

## 1. Solution overview

On a Kubernetes cluster, exposing RDMA-capable NICs into Pods requires
three cooperating controllers:

- **NVIDIA Network Operator**, which deploys and manages the Mellanox
  OFED driver (optional on in-kernel-OFED hosts), the
  `nv-ipam`/`whereabouts` IP-address-management plugin, the SR-IOV
  device plugin, the Multus meta-CNI, and the NVIDIA IPoIB / RDMA
  shared-device plugins.
- **SR-IOV Network Operator**, which drives the per-node VF
  configuration: it writes `max_vfs`, sets the VF link type (Ethernet
  vs InfiniBand), and reconciles the `SriovNetworkNodePolicy` CRs
  against the hardware.
- **Multus CNI**, which lets a Pod request a secondary network via the
  `k8s.v1.cni.cncf.io/networks` annotation.

The deliverable is a cluster on which a Pod that annotates for
`sriov-rdma` gets a VF, sees `/dev/infiniband/uverbs*`, exposes the VF
as a Linux interface, and can run an RDMA ping to a peer Pod on
another node. This solution gives a worked deployment, the four CRs
that have to exist, a verification Pod, and a grading rubric.

Assumptions for the worked example:

- One ConnectX-6/7 per worker node, Ethernet transport (RoCEv2);
  InfiniBand variants are noted inline where the CRs differ.
- Kubernetes ≥ 1.27, Helm ≥ 3.14.
- OFED either in-kernel (recent RHEL/Ubuntu) or managed by the
  Network Operator.

## 2. Implementation

### 2.1 Install the two operators

Add the NVIDIA Helm repo and install both operators into dedicated
namespaces. The SR-IOV Network Operator is a component of the NVIDIA
offering but installs cleanly standalone; the Network Operator can
consume it either way.

```bash
helm repo add nvidia https://helm.ngc.nvidia.com/nvidia
helm repo update

kubectl create ns nvidia-network-operator
kubectl create ns sriov-network-operator

# SR-IOV operator first; the Network Operator depends on its CRDs.
helm install sriov-network-operator \
  nvidia/sriov-network-operator \
  -n sriov-network-operator \
  --set operator.resourcePrefix=nvidia.com \
  --wait

# Network Operator — enable the SR-IOV device plugin, Multus, and
# the NVIDIA IPAM plugin. Leave OFED off here only if the host kernel
# already ships a supported mlx5 stack.
helm install network-operator \
  nvidia/network-operator \
  -n nvidia-network-operator \
  --set sriovDevicePlugin.deploy=true \
  --set secondaryNetwork.multus.deploy=true \
  --set secondaryNetwork.cniPlugins.deploy=true \
  --set secondaryNetwork.ipamPlugin.deploy=true \
  --set ofedDriver.deploy=false \
  --wait
```

After this completes, `kubectl get pods -A | grep -Ei 'sriov|multus|network-operator'`
should list a pod per component on every worker.

### 2.2 Label nodes

The operators only touch nodes that opt in. For most production
installs a dedicated feature label is cleaner than relying on default
node selectors:

```bash
kubectl label node gpu-node-01 \
  feature.node.kubernetes.io/pci-15b3.present=true \
  network.nvidia.com/operator.enabled=true
```

`pci-15b3.present=true` is the Node Feature Discovery (NFD) label the
Network Operator looks for; `15b3` is the Mellanox PCI vendor ID.

### 2.3 CR #1 — SriovNetworkNodePolicy (hardware configuration)

```yaml
apiVersion: sriovnetwork.openshift.io/v1
kind: SriovNetworkNodePolicy
metadata:
  name: rdma-roce-pool
  namespace: sriov-network-operator
spec:
  # Which nodes to configure.
  nodeSelector:
    feature.node.kubernetes.io/pci-15b3.present: "true"

  # How many VFs to carve out per matching NIC.
  numVfs: 8

  # Which PF(s) to target. "pfNames" lets you target by interface name,
  # "deviceID"+"vendor" lets you target by hardware.
  nicSelector:
    vendor: "15b3"
    deviceID: "101d"              # ConnectX-6; "101f" for ConnectX-7
    pfNames: ["ens1f0np0"]

  # Link type: 'eth' for RoCE, 'ib' for InfiniBand.
  linkType: eth

  # Keep RDMA capability on the VF; without this you get a plain NIC.
  isRdma: true

  # The resource name Pods will request. Operator-prefixed via helm.
  resourceName: sriov_rdma_roce
```

For an InfiniBand build, change `linkType: ib` and set a separate
`resourceName`, e.g. `sriov_rdma_ib`.

Reconciliation is destructive: the operator drains the node, loads
`max_vfs=N` on the PF, and brings the node back. Expect one node
drain per policy change.

### 2.4 CR #2 — SriovNetwork (CNI/NetworkAttachment definition)

```yaml
apiVersion: sriovnetwork.openshift.io/v1
kind: SriovNetwork
metadata:
  name: sriov-rdma
  namespace: sriov-network-operator
spec:
  # Must match the resourceName above, with the configured prefix.
  resourceName: sriov_rdma_roce

  # The namespace Pods using this network will live in. The operator
  # creates the NetworkAttachmentDefinition there.
  networkNamespace: default

  # IPAM — use whereabouts / nv-ipam / static. Example: static-free
  # IP pool managed by whereabouts.
  ipam: |
    {
      "type": "whereabouts",
      "range": "10.20.0.0/16",
      "gateway": "10.20.0.1"
    }

  # Jumbo MTU for RoCE/IB. 9000 is standard; verify host-side MTU
  # matches before enabling.
  mtu: 9000

  # VLAN (RoCE only). Leave unset for IB.
  vlan: 100
```

After both CRs reconcile, `kubectl get net-attach-def -n default`
lists `sriov-rdma` and `kubectl describe node gpu-node-01 | grep
sriov_rdma_roce` shows the allocatable resource count.

### 2.5 CR #3 — IPoIB / RDMA shared device plugin (IB only)

For InfiniBand workloads that cannot use SR-IOV (e.g., hosts with
single-tenant IB and no PKey separation), the NVIDIA shared-device
plugin exposes the host RDMA device directly. For the SR-IOV path
above this is not needed; it is listed here only to answer the
"which plugin do I use" decision.

### 2.6 Verification Pod

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: rdma-test
  namespace: default
  annotations:
    k8s.v1.cni.cncf.io/networks: sriov-rdma
spec:
  restartPolicy: Never
  containers:
  - name: rdma
    image: mellanox/rping-test:latest
    securityContext:
      capabilities:
        add: [IPC_LOCK]
    resources:
      limits:
        nvidia.com/sriov_rdma_roce: "1"
      requests:
        nvidia.com/sriov_rdma_roce: "1"
    command: ["sleep", "infinity"]
```

Inside the Pod, the learner must see:

- A new interface named `net1` (or whatever Multus assigns) with an IP
  from the `whereabouts` range.
- `/dev/infiniband/uverbs*` character device.
- `ibv_devices` listing at least one `mlx5_` entry.
- An `ibv_rc_pingpong` to a peer Pod on another node completes.

### 2.7 Decision rationale (why each knob)

1. **`isRdma: true`** — a VF without this flag is a normal NIC; the
   `uverbs` devices are not exposed. Easy to miss because the Pod
   "works" until an RDMA verb is called.
2. **`deviceID` plus `pfNames`** — matching only on `vendor: 15b3`
   catches every Mellanox NIC including the management port on
   DPU-equipped hosts. Always pin by `deviceID` and `pfNames`.
3. **`resourceName` in CR #1 must equal `resourceName` in CR #2** —
   a mismatch results in `SriovNetwork` reconciling fine and Pods
   admitting fine, but the scheduler never finds a node that advertises
   both resources together.
4. **MTU jumbo** — NCCL and `ibv_*` traffic assumes 9000-byte MTU for
   RoCE in most reference designs. Setting it on the SriovNetwork
   without setting it on the PF and the fabric produces silent frag /
   PFC headaches.
5. **IPAM choice** — `whereabouts` is the safe default; `nv-ipam` is
   the NVIDIA-managed alternative installed by the Network Operator.
   Do *not* use `host-local`: it is per-node and cannot deduplicate
   across the cluster.

## 3. Validation steps

A reviewer should be able to reproduce all of:

1. `kubectl get pods -n sriov-network-operator -o wide` and
   `kubectl get pods -n nvidia-network-operator -o wide` show every
   component in `Running` state, one copy per expected node.
2. `kubectl get sriovnetworknodestate -n sriov-network-operator` shows
   `syncStatus: Succeeded` on every node.
3. `kubectl describe node <worker> | grep sriov_rdma_roce` reports
   `Allocatable` equal to `numVfs` from the policy.
4. `kubectl get net-attach-def -n default sriov-rdma -o yaml` exists
   and references the correct resource name.
5. `kubectl exec rdma-test -- ip -o link` shows `net1` (or similar)
   with an IP from `10.20.0.0/16`.
6. `kubectl exec rdma-test -- ibv_devices` lists at least one
   `mlx5_` device.
7. Two `rdma-test` Pods scheduled on different nodes exchange a
   successful `ibv_rc_pingpong` round.
8. On the host, `ip link show <PF>` reports `vf N MAC ..., spoof
   checking on, link-state auto, trust on` for every carved VF.

## 4. Rubric / review checklist

| #   | Criterion                                                                                               | Weight |
| --- | ------------------------------------------------------------------------------------------------------- | ------ |
| R1  | Both operators installed with pinned Helm chart versions recorded in the submission.                    | 10%    |
| R2  | Node labels are used for opt-in; no cluster-wide default selector left on.                              | 5%     |
| R3  | `SriovNetworkNodePolicy` pins by `vendor+deviceID+pfNames` and sets `isRdma: true` and correct `linkType`. | 15%    |
| R4  | `SriovNetwork` `resourceName` matches the policy; IPAM is `whereabouts` or `nv-ipam` with rationale.    | 10%    |
| R5  | MTU, VLAN, and PKey choices are consistent with the host-side fabric configuration.                     | 10%    |
| R6  | Verification Pod requests the resource and sets `IPC_LOCK`; evidence attached.                          | 10%    |
| R7  | `net-attach-def`, `sriovnetworknodestate`, and `Allocatable` outputs all attached and consistent.       | 10%    |
| R8  | Cross-node `ibv_rc_pingpong` or equivalent RDMA traffic log attached.                                   | 15%    |
| R9  | Submission documents the node-drain behaviour on VF count change.                                       | 5%     |
| R10 | At least one failure mode (resource name mismatch, forgotten `isRdma`) is named and detected.           | 10%    |

Pass bar: ≥ 70% total *and* R3 and R8 both scored.

## 5. Common mistakes

- **Forgetting `isRdma: true`.** Pod works, IP works, `ibv_devices`
  is empty. The learner spends hours blaming the CNI.
- **`resourceName` typo between policy and network CR.** Scheduler
  sees two resources that never coexist on the same node; Pod stays
  `Pending` with a cryptic `Insufficient nvidia.com/...` message.
- **Running the operators in the same namespace.** Helm charts have
  overlapping resource names (`network-operator` vs
  `sriov-network-operator` controller manager both want certain
  RBAC); keep them separated.
- **Changing `numVfs` on a running cluster without draining.** The
  operator does drain, but if a workload has `tolerations` that defeat
  the drain, the node reboots mid-training. Pause workloads before
  policy edits.
- **Mixing `linkType: eth` and `linkType: ib` on the same PF.** The
  transport is per-port; a PF can be either Ethernet or IB, not both.
  Attempting it logs a reconcile error.
- **Using `host-local` IPAM.** Addresses collide across nodes once
  a Pod moves; `whereabouts` or `nv-ipam` avoids it.
- **Skipping `IPC_LOCK` capability.** Without it, RDMA memory
  registration fails under some kernels; the Pod runs but `ibv_reg_mr`
  returns ENOMEM-like errors.
- **Trusting `nvidia.com/gpu` requests to co-schedule with the VF.**
  They don't: GPU and VF are independent resources. For rail-aligned
  placement, use the SR-IOV network per-GPU with a topology-aware
  scheduler (see exercise-04).

## 6. References

- NVIDIA, *Network Operator* documentation — Helm values, component
  matrix, upgrade procedure:
  <https://docs.nvidia.com/networking/display/cokan10/network+operator>
- NVIDIA, *SR-IOV Network Operator* repository — CRDs, controller
  reconciliation behaviour:
  <https://github.com/k8snetworkplumbingwg/sriov-network-operator>
- CNCF / Network Plumbing WG, *Multus CNI* —
  <https://github.com/k8snetworkplumbingwg/multus-cni>
- CNCF / Network Plumbing WG, *Whereabouts IPAM* —
  <https://github.com/k8snetworkplumbingwg/whereabouts>
- NVIDIA, *NVIDIA IPAM Plugin (nv-ipam)* —
  <https://github.com/Mellanox/nvidia-k8s-ipam>
- NVIDIA, *RDMA shared device plugin* —
  <https://github.com/Mellanox/k8s-rdma-shared-dev-plugin>
- Kubernetes, *Network Plugins (CNI)* reference —
  <https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/network-plugins/>
- Kubernetes, *Node Feature Discovery* —
  <https://kubernetes-sigs.github.io/node-feature-discovery/>

<!-- Source-policy note: the role-level approved sources (OWASP ML Top
10, MITRE ATLAS, NIST AI RMF) address AI system risk and do not cover
Kubernetes CNI plumbing. Official NVIDIA, Kubernetes, and
Network-Plumbing-WG documentation above are the authoritative
references for this topic. -->
