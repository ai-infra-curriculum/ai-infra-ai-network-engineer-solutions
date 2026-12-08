# exercise-03: BlueField DPU Trust-Boundary Build — Solution

## 1. Solution overview

A Data Processing Unit (DPU) — in NVIDIA's lineup, the BlueField
family, publicly documented as of this writing through BlueField-3 and
with BlueField-4 announced — is a smart NIC with its own ARM CPU
complex, memory, and management plane. Operationally it becomes the
network device as seen by the host, while the host sees only the
virtual functions (VFs) or sub-functions (SFs) the DPU chooses to
expose. That property makes the DPU a hardware-enforced
*trust boundary* between tenant workloads (running on the host GPU/CPU)
and infrastructure code (running on the DPU ARM).

This exercise is a *build* exercise: the learner stands up a DPU in
DPU mode, configures OVS hardware offload with per-tenant encapsulation,
enables the DPU's attestation / root-of-trust path, and demonstrates
that a privileged user on the host cannot:

- change the OVS flow table that steers their own traffic,
- reconfigure the physical port, SR-IOV allocation, or RDMA
  partitions, or
- read the DPU's management-plane secrets.

Scope boundaries:

- The build uses NVIDIA BlueField as the reference platform because it
  is the DPU most heavily deployed in AI fabrics as of 2026 and the
  documentation set is public (DOCA, BF Reference Platform Guide).
  The same architectural pattern applies to AMD/Pensando DSC and
  Intel IPU; vendor commands differ, the boundary does not.
- The DPU is treated here strictly as a *network trust boundary*. DPU
  storage-emulation (SNAP / Virtio-blk) and DPU-side AI inference are
  mentioned only where they change the threat model.

## 2. Implementation — worked build

### 2.1 Pick the DPU operating mode

BlueField ships with three selectable modes (`mlxconfig -d <dev> q`):

| Mode | Who controls PF/VF | Use for a trust boundary? |
| --- | --- | --- |
| **DPU mode** (SMART_NIC) | DPU ARM owns the embedded PF (EPF); host sees VFs only via the DPU | Yes — the only mode that gives the DPU a mandatory position in the data path. |
| **NIC mode** | Host owns the PF; DPU ARM is accessible but not inline | No — the DPU becomes an optional accelerator; the host can bypass it. |
| **Separated host mode** | Host and DPU each own a physical function with its own management plane | Partial — fine for operator-owned hosts; not an isolation boundary against a hostile tenant. |

Pick **DPU mode**. The whole point of the exercise is that the host
has no choice but to go through the DPU.

Set it:

```bash
# On the host, with mstflint/mlxconfig installed:
mlxconfig -d 03:00.0 set INTERNAL_CPU_MODEL=1          # BF DPU-mode
mlxconfig -d 03:00.0 set INTERNAL_CPU_PAGE_SUPPLIER=1  # ECPF owns MR
mlxconfig -d 03:00.0 set INTERNAL_CPU_ESWITCH_MANAGER=1
mlxconfig -d 03:00.0 set INTERNAL_CPU_IB_VPORT0=1
mlxconfig -d 03:00.0 set INTERNAL_CPU_OFFLOAD_ENGINE=0 # HOST/0=yes, DPU/1=no
# Cold-boot the host; the DPU ARM boots first, host enumerates its
# representor devices second.
```

After the reboot, `lshw -c network` on the host shows only the
host-facing representor devices (one per VF). The physical port, its
RDMA partitions, and the e-switch flow table are only reachable from
the DPU ARM.

### 2.2 Boot the DPU with an attested image

The DPU's own boot chain is the root of the trust boundary; if the
boot image is swappable without attestation, the boundary doesn't
exist.

- Burn only the vendor-signed BFB (BlueField Bundle) image via the
  Rshim interface (`bfb-install --rshim rshim0 --bfb <signed.bfb>`).
  The platform verifies the vendor signature in ROM; in NVIDIA's
  current BF-3 firmware, this is Hardware Root of Trust (HRoT) with
  the key fused at manufacture.
- Enable Secure Boot on the DPU Linux (grub, shim, kernel modules
  under UEFI Secure Boot). The vendor's reference image ships with
  this enabled; verify with `mokutil --sb-state` from the ARM Linux.
- Configure the TPM 2.0 on the DPU to seal DPU-side disk encryption
  keys to PCRs 0/2/4/7. A tampered boot chain will fail to unseal.
- Join the DPU to a remote attestation service (DOCA's DPF, or a
  vendor-neutral service such as a Keylime verifier, or a TPM-backed
  SPIRE node attestor). The DPU must not route tenant traffic until
  attestation succeeds on first boot after every image change.

Document the measured-boot evidence the DPU emits (PCR values + quote)
as the artefact that proves the boundary is intact. Store these in the
operator's platform log; alarm on quote mismatch.

### 2.3 Wire the host as a tenant

From the host's perspective it now has a PCIe function that looks like
any ConnectX, except the e-switch is on the DPU. Spin up a tenant VF
per container / VM:

```bash
echo 8 > /sys/class/net/enp3s0f0np0/device/sriov_numvfs
```

On the DPU ARM, the corresponding `pf0vf0..pf0vf7` representors appear.
Attach them to an OVS bridge in hardware-offload mode:

```bash
# On the DPU ARM.
ovs-vsctl set Open_vSwitch . other_config:hw-offload=true
ovs-vsctl set Open_vSwitch . other_config:tc-policy=skip_sw
systemctl restart openvswitch-switch

ovs-vsctl add-br br-tenant
ovs-vsctl add-port br-tenant p0                # uplink to leaf
ovs-vsctl add-port br-tenant pf0vf0 tag=100    # Tenant A VF 0
ovs-vsctl add-port br-tenant pf0vf1 tag=200    # Tenant B VF 0
# ...

# Encap and ACL rules flow in via OpenFlow or ovn-northd.
```

`hw-offload=true` with `tc-policy=skip_sw` is the critical pair: it
forces OVS to install flows into the e-switch via TC flower, so
a flow that cannot be hardware-offloaded is *dropped*, not silently
software-forwarded. That removes the slow-path that a sophisticated
tenant could use to exhaust DPU CPU.

### 2.4 Tenant-scoped RDMA via SF, not VF

For RDMA / RoCE isolation the VF path still exposes a shared e-switch.
NVIDIA's *scalable function* (SF, alias "sub-function") gives a
per-tenant RDMA resource container with its own `/dev/infiniband/rdmaX`
and can be programmed with its own pKey (IB) or VXLAN encap (RoCE):

```bash
# On the DPU ARM.
devlink dev eswitch set pci/0000:03:00.0 mode switchdev
devlink port add pci/0000:03:00.0 flavour pcisf pfnum 0 sfnum 10
devlink port function set <port> state active
# Bind the SF to the tenant namespace on the host via auxbus.
```

The SF appears on the host as a regular `mlx5_core` interface in its
own namespace; its RDMA device is not shared across tenants. This is
the recommended RDMA isolation path per the MLNX_OFED and DOCA
documentation.

Combine with the pKey configuration from exercise-02: each SF is
added to exactly one tenant partition on OpenSM.

### 2.5 Management-plane lockdown

Rshim, BMC-side console, and OOB SSH to the DPU must be on a
management VLAN unreachable from the tenant data-plane. The threat
model in §2.6 assumes a *privileged host-root adversary*; that
adversary can `modprobe rshim` or reinstall the driver from a local
package at will, so disabling Rshim on the host side (`rmmod rshim`,
module blacklist, package removal) is advisory-only, not a control.
The hardware-enforced controls are issued from the **DPU ARM** and
persist across host reboots and host-kernel reinstalls.

- **Restrict host privileges from the DPU ARM.** NVIDIA's
  `mlxprivhost` applies a boot-sticky host-restriction policy to the
  embedded PF; in `restricted` mode the host cannot change port
  configuration, cannot program the e-switch, and — critically — the
  Rshim BAR (BAR0 of the EPF, which the host-side `rshim` driver
  attaches to) is hidden from the host enumeration.

  ```bash
  # On the DPU ARM, as root. mst must be started on the DPU's local
  # MST device (not the host-side one).
  mst start
  mlxprivhost -d /dev/mst/mt41692_pciconf0 r --disable_rshim \
      --disable_tracer --disable_counter_rd --disable_port_owner
  # Persist across host cold-boot:
  mlxconfig -d /dev/mst/mt41692_pciconf0 set HOST_PRIVILEGE_LEVEL=RESTRICT
  # Reboot the host (not the DPU) to re-enumerate PCIe without Rshim BAR.
  ```

  After the host reboots, `lspci -v -s 03:00.0` on the host no longer
  reports the Rshim BAR, and `modprobe rshim` succeeds but the driver
  finds no device to bind. A hostile host-root user can still unload
  and reload the module; it will keep finding nothing, because the BAR
  itself is gone until the operator reverses the DPU-side policy.

- **Block the external Rshim-over-USB serial path.** The BF reference
  platform exposes a USB-C Rshim path that is independent of PCIe.
  Disconnect the cable in production, and if the deployment demands
  it can stay connected, set the BMC-side USB policy to admin-only or
  seal the port physically. Nothing software-level on the host can
  reach this path, but a technician with physical access can — treat
  it as part of the physical-security envelope.

- **Front the DPU OOB NIC (`oob_net0`) on the operator-managed
  management VLAN only.** The OOB path bypasses tenant VLANs entirely
  and must land on the operator's bastion network.
- **Rotate the DPU `ubuntu`/`root` default password on first boot.**
  Switch to SSH key auth with the operator's bastion key only; disable
  password auth in `sshd_config`.
- **Disable DOCA Telemetry Service listeners on the host-facing side.**
  DTS can expose counters to the host; bind listeners to `oob_net0`
  only, or disable `doca_telemetry_host_agent` entirely.

### 2.6 Negative tests the tenant must fail

The build is only trustworthy if a privileged tenant user cannot
reach past the boundary. Verify the four tests below *from the
host*, logged in as root on the tenant namespace:

1. **E-switch flow table write.**
   `ovs-vsctl` / `tc flower add` against the DPU's bridge must fail;
   the tool does not see the DPU bridge. The host's view is only its
   own VF representors.
2. **PF reconfig.**
   `mlxconfig -d 03:00.0 set <any>` returns `-E_CMDIF_BAD_OP` or
   "operation not permitted" because the embedded PF (EPF) is on the
   DPU, not the host. If the host *can* set configuration, the DPU is
   not in DPU mode.
3. **RDMA partition tamper.**
   `ibv_modify_qp` to a pKey that was not granted to this SF returns
   `EINVAL`. Attempting to create a QP with a hard-coded pKey the host
   isn't a member of fails.
4. **Rshim access — survives a privileged reload.**
   `cat /dev/rshim0/misc` returns `No such device`. The test must
   also demonstrate that `modprobe rshim` (or `modprobe -r rshim &&
   modprobe rshim`, or installing a fresh `rshim` package) by a
   host-root user does **not** restore the device, because the Rshim
   BAR has been removed from the host's PCIe enumeration by the
   DPU-side `mlxprivhost --disable_rshim` policy in §2.5. If the
   device *does* reappear after a host-side reload, the lockdown was
   done on the host side only and is not a trust boundary against
   the privileged-host-root adversary.

Document the `strace -e trace=ioctl,openat` traces of each failing
test as the drill artefact.

### 2.7 Observability of the boundary

Expose from the DPU ARM, *not* from the host:

- `ovs-ofctl dump-flows` counters per tenant representor.
- `tc -s filter show dev <rep>` for TC-flower offloaded entries.
- `mlxreg -d <dev> --reg_name PPLM` to confirm the physical port is
  programmed by the DPU (if the host owned it, this register would be
  writeable from the host).
- Attestation state: the last TPM quote PCR hash and its verifier
  status.

Feed these into the fabric-observability pipeline (exercise material
from mod-109) with a tenant tag so leak hunting is possible without
giving the tenant visibility into other tenants.

## 3. Validation steps

A submission is valid if the evaluator can verify all of:

1. `mlxconfig -d <dev> q | grep INTERNAL_CPU_MODEL` returns `1`
   (SMART_NIC / DPU mode) on every host under test.
2. The DPU boot log shows Secure Boot enabled and a successful
   remote-attestation outcome (SPIRE node attestor success / Keylime
   quote verified / DOCA DPF enrolment success — any one).
3. `ovs-vsctl show` on the DPU ARM lists the tenant representors with
   `hw-offload=true` and `tc-policy=skip_sw`.
4. Each tenant VF or SF is in exactly one VLAN / pKey; no tenant
   representor is also attached to a shared "management" bridge.
5. All four negative tests in §2.6 fail with the quoted error strings,
   and the strace output is attached.
6. DPU-side `mlxprivhost -d <dev> r --disable_rshim` and
   `HOST_PRIVILEGE_LEVEL=RESTRICT` are applied, and evidence is
   captured from the host (`lspci -v -s 03:00.0` showing no Rshim
   BAR; `modprobe rshim` followed by `ls /dev/rshim*` returning no
   device). The OOB management path is on a separate VLAN with
   evidence (`ip -d link show`).
7. A one-page threat model names which user class can reach which
   control surface, and which is blocked by the DPU vs by host-local
   policy — this is what makes the build a *trust boundary* rather
   than a convenient SmartNIC.

## 4. Rubric / review checklist

| # | Criterion | Weight |
| - | --- | --- |
| R1 | DPU is in DPU-mode (SMART_NIC), confirmed from `mlxconfig` output on the host. | 15% |
| R2 | Boot chain is attested: Secure Boot on, TPM quote captured, signed BFB only. | 15% |
| R3 | Tenant isolation uses OVS hw-offload + `tc-policy=skip_sw`, or an equivalent that fails closed on unsupported flows. | 15% |
| R4 | RDMA tenancy uses SFs (or equivalent) rather than shared VFs on one PF. | 10% |
| R5 | All four negative tests (§2.6) executed and failing as expected. | 20% |
| R6 | Management plane (Rshim, OOB NIC, DOCA services) is isolated from the tenant data-plane. | 10% |
| R7 | Observability exposes DPU-side counters without leaking cross-tenant data. | 10% |
| R8 | Threat model page explicitly names what the DPU protects against and what it does not (e.g., it does not protect against a compromised DPU image). | 5% |

Pass bar: ≥ 70% total *and* R1, R2, R5 all scored.

## 5. Common mistakes

- **Leaving the DPU in NIC mode "for compatibility".** The host still
  works, flows still forward, but the trust boundary is absent.
- **Running `hw-offload=true` without `tc-policy=skip_sw`.** A flow
  that the hardware can't offload silently falls back to the DPU ARM's
  software datapath; a hostile tenant can flood unsupported-match
  flows to exhaust DPU CPU.
- **Using VFs where SFs are warranted.** VFs give per-tenant Ethernet
  isolation but share an `mlx5_core` RDMA device. For RDMA tenancy
  use SFs so each tenant has its own `rdma` device and pKey binding.
- **Relying on host-side Rshim disablement.** `rmmod rshim`, a module
  blacklist, or removing the `rshim` package is trivially reversible
  by a host-root adversary and leaves the BAR enumerable. The control
  is DPU-side `mlxprivhost --disable_rshim` + `HOST_PRIVILEGE_LEVEL=
  RESTRICT`, which removes the Rshim BAR from the host's PCIe view so
  the host-side driver has no device to bind even if reloaded.
- **Skipping attestation and trusting that the vendor signature is
  enough.** A signed but *outdated* BFB with a known CVE still
  installs cleanly; attestation + measured boot is what catches the
  difference.
- **Putting the DPU OOB NIC on the same VLAN as tenants.** The DPU is
  now reachable from tenant userspace via its management IP; a
  CVE in DOCA or OVS becomes a tenant-escape primitive.
- **Trusting host-reported OVS counters.** Those counters are the DPU
  ARM's view exported via the host for convenience; verify from the
  DPU ARM directly to avoid a spoof-the-counters attack.
- **Forgetting that the DPU operator is a trust principal.** The DPU
  blocks a tenant from reaching the fabric control plane; it does not
  protect tenants from a malicious *operator* who owns the DPU. State
  this explicitly in the threat model.

## 6. References

- NVIDIA, *BlueField DPU Reference Platform Guide* — hardware
  architecture, PF/EPF split, INTERNAL_CPU_MODEL semantics:
  <https://docs.nvidia.com/networking/display/bluefielddpu>
- NVIDIA, *DOCA Documentation* — DPU mode, SF/auxbus, OVS hardware
  offload, DOCA Platform Framework (DPF) for attestation:
  <https://docs.nvidia.com/doca/>
- NVIDIA, *MLNX_OFED User Manual*, "Scalable Functions (SFs)"
  chapter: <https://docs.nvidia.com/networking/>
- Linux kernel documentation, `Documentation/networking/devlink/`:
  <https://www.kernel.org/doc/html/latest/networking/devlink/index.html>
- Open vSwitch documentation, *Open vSwitch with TC flower hardware
  offload*: <https://docs.openvswitch.org/en/latest/howto/tc/>
- Trusted Computing Group, *TPM 2.0 Library Specification* (for the
  measured-boot / PCR sealing model used in §2.2):
  <https://trustedcomputinggroup.org/resource/tpm-library-specification/>
- NIST SP 800-155, *BIOS Integrity Measurement Guidelines* (platform
  firmware integrity, Secure Boot measurements):
  <https://csrc.nist.gov/pubs/sp/800/155/ipd>
- NIST SP 800-193, *Platform Firmware Resiliency Guidelines*:
  <https://csrc.nist.gov/pubs/sp/800/193/final>
- NIST SP 800-207, *Zero Trust Architecture* (for the
  policy-enforcement-point framing adopted by the DPU — see also
  exercise-04): <https://csrc.nist.gov/pubs/sp/800/207/final>
- SPIFFE/SPIRE documentation, *TPM node attestor*, as one
  vendor-neutral path for §2.2:
  <https://spiffe.io/docs/latest/deploying/spire_agent/>

<!-- Source-policy note: MITRE ATLAS techniques AML.T0012 "Valid
Accounts" and AML.T0040 "ML Model Inference API Access" describe why a
tenant must be forcibly separated from the infrastructure control
plane — the DPU is the control that denies both in the fabric. OWASP
ML05:2023 "Model Theft" is an adjacent concern for a DPU-hosted
inference service. The IEEE/IETF/NIST and vendor documentation above
remain the authoritative sources for the specific controls built in
this exercise. -->
