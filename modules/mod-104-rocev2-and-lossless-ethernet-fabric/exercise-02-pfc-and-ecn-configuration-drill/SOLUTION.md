# exercise-02: PFC and ECN Configuration Drill — Solution

## 1. Solution overview

This is a hands-on implementation exercise. The learner must produce a
working, defensible PFC + ECN configuration for the RoCEv2 priority on
(a) a sending RNIC and (b) a leaf/ToR switch. The grader is checking
three things:

1. **Classification is consistent end-to-end.** The same DSCP/PCP value
   is mapped to the same traffic class on hosts and switches. One
   mis-remap and the lossless guarantee is gone.
2. **ECN fires first, PFC is the backstop.** WRED thresholds are set
   well below PFC XOFF thresholds so that the congestion-control loop
   has a chance to react before link-level pause is asserted.
3. **PFC storm protection exists.** Watchdogs and per-port deadlock
   detection are configured so that a single bad NIC cannot freeze a
   priority across the whole fabric.

The solution below is the reference configuration for a RoCE priority
on **PCP 3 / DSCP 26 (AF31)** — the convention used by most Mellanox/
NVIDIA and Broadcom reference designs. Values are starting points; real
deployments tune per link speed, per switch buffer architecture, and
per workload.

## 2. Worked answer / Implementation (configuration snippets)

### 2.1 Host side — Linux + Mellanox ConnectX RNIC

```bash
# 1) Pick the RoCE priority (TC) and the DSCP that carries it.
#    Convention: TC 3, DSCP 26 (AF31), PCP 3.
NIC=mlx5_0
NETDEV=ens1f0
ROCE_PRIO=3
ROCE_DSCP=26

# 2) Set RoCE to DSCP-based mode (RoCE v2 over an IP fabric).
#    cma_roce_mode = 2 selects RoCEv2 globally.
cma_roce_mode -d ${NIC} -p 1 -m 2
cma_roce_tos -d ${NIC} -t $(( ROCE_DSCP << 2 ))   # ToS = DSCP << 2

# 3) Map DSCP -> TC (priority) on the NIC egress and ingress.
mlnx_qos -i ${NETDEV} --trust=dscp
mlnx_qos -i ${NETDEV} --prio_tc=0,0,0,${ROCE_PRIO},0,0,0,0
mlnx_qos -i ${NETDEV} --dscp2prio set,${ROCE_DSCP},${ROCE_PRIO}

# 4) Enable PFC on the RoCE priority only.
mlnx_qos -i ${NETDEV} --pfc 0,0,0,1,0,0,0,0

# 5) Enable ECN for the DCQCN reaction on this priority.
echo 1 > /sys/class/net/${NETDEV}/ecn/roce_np/enable/${ROCE_PRIO}
echo 1 > /sys/class/net/${NETDEV}/ecn/roce_rp/enable/${ROCE_PRIO}
# (Leave the vendor defaults for Rp/Np timers unless you have a reason
#  to change them; DCQCN defaults are documented in the MLNX_OFED guide.)

# 6) Sanity: do NOT run RoCE on an interface that is also doing
#    best-effort bulk TCP into the same priority. Mixing kills the
#    lossless guarantee.
```

Verification:

```bash
mlnx_qos -i ${NETDEV}                    # show PFC/ETS/DSCP mapping
ethtool -S ${NETDEV} | grep -E 'prio3|cnp|pause'
```

### 2.2 Switch side — vendor-neutral intent

The intent, which every modern NOS can express, is:

1. **Trust DSCP** on all server-facing ports (do not trust PCP alone —
   PCP is stripped on untagged frames).
2. **Map DSCP 26 → TC 3** (and all other DSCP → TC 0, best effort).
3. **TC 3 queue = lossless** (no tail drop, WRED off for drop, WRED on
   for ECN marking).
4. **PFC enabled on TC 3** on both ingress and egress.
5. **ECN marking enabled on TC 3** with WRED thresholds below PFC XOFF.
6. **PFC watchdog enabled on TC 3** with a detect timer around
   100–200 ms and an auto-restore action.

### 2.3 Switch side — SONiC (CLI + config DB)

SONiC expresses the above through the `BUFFER_*`, `QOS_MAP`, and
`PFC_WD` tables. A minimum reference (abbreviated for clarity) is:

```json
{
  "DSCP_TO_TC_MAP": {
    "AZURE": { "26": "3" }
  },
  "TC_TO_PRIORITY_GROUP_MAP": {
    "AZURE": { "3": "3" }
  },
  "TC_TO_QUEUE_MAP": {
    "AZURE": { "3": "3" }
  },
  "PORT_QOS_MAP": {
    "Ethernet0": {
      "dscp_to_tc_map":          "AZURE",
      "tc_to_pg_map":            "AZURE",
      "tc_to_queue_map":         "AZURE",
      "pfc_enable":              "3",
      "pfc_to_queue_map":        "AZURE"
    }
  },
  "BUFFER_PROFILE": {
    "pg_lossless_100000_5m_profile": {
      "pool":           "ingress_lossless_pool",
      "xon":            "19456",
      "xoff":           "40960",
      "size":           "60416",
      "dynamic_th":     "0"
    }
  },
  "WRED_PROFILE": {
    "AZURE_LOSSLESS": {
      "ecn":            "ecn_all",
      "wred_green_enable":"true",
      "green_min_threshold": "150000",
      "green_max_threshold": "1500000",
      "green_drop_probability":"5"
    }
  },
  "PFC_WD": {
    "GLOBAL": {
      "POLL_INTERVAL": "200"
    },
    "Ethernet0": {
      "action":       "drop",
      "detection_time":"200",
      "restoration_time":"1100"
    }
  }
}
```

Key tuning rules of thumb (NOT hard values):

- `xoff` ≥ `2 × MTU × cable-RTT-in-link-pairs` plus a margin — the
  switch must be able to absorb what's already on the wire when it
  asserts PAUSE. Vendor calculators (NVIDIA Cumulus `mlnx_qos`,
  Broadcom buffer tools) give per-SKU numbers. (Plug the target
  switch silicon — Tomahawk 4/5, Spectrum-3/4, Trident 4 — into the
  vendor's current headroom formula before committing values; the
  constants differ per generation.)
- `green_min_threshold` (ECN marking start) should be well below `xoff`
  (PFC trigger) so ECN marks before PFC pauses — a common ratio is
  marking at ~15–25 % of PFC headroom. Confirm with switch vendor
  guidance for the SKU.
- `pfc_wd detection_time` of 100–300 ms is a typical balance between
  false positives and real deadlock protection.

### 2.4 Switch side — Cumulus Linux (NVUE)

```bash
# Ingress trust + classification
nv set qos remark trust dscp
nv set qos remark dscp 26 traffic-class 3

# Lossless priority group / egress queue
nv set qos congestion-control profile roce-pcc ingress-buffer-profile roce
nv set qos congestion-control profile roce-pcc egress-buffer-profile roce
nv set qos pfc profile roce priority 3 enable

# ECN / RED on TC 3
nv set qos ecn profile roce priority 3 min-threshold 150000
nv set qos ecn profile roce priority 3 max-threshold 1500000
nv set qos ecn profile roce priority 3 probability 5

# PFC watchdog
nv set qos pfc-watchdog profile roce priority 3 detect-time 200
nv set qos pfc-watchdog profile roce priority 3 restore-time 1100
nv set qos pfc-watchdog profile roce priority 3 action drop

# Apply to server-facing + fabric-facing ports
nv set interface swp1-32 qos congestion-control profile roce-pcc
nv set interface swp1-32 qos pfc profile roce
nv set interface swp1-32 qos ecn profile roce
nv set interface swp1-32 qos pfc-watchdog profile roce
nv config apply
```

### 2.5 Switch side — Arista EOS

```text
! Trust and classify
qos map dscp 26 to traffic-class 3
qos trust dscp

! Lossless config for TC3
platform trident mmu queue profile roce
   drop-eligible disable queue 3
   wred ecn queue 3 min-threshold 150 kbytes max-threshold 1500 kbytes probability 5
!
interface Ethernet1-32
   priority-flow-control mode on
   priority-flow-control priority 3 no-drop
   qos trust dscp
   service-profile roce
!
priority-flow-control watchdog
   watchdog action error-disable
   watchdog detection-time 200
   watchdog restoration-time 1100
   watchdog port Ethernet1-32 priority 3
```

(Exact CLI differs between EOS releases; the above matches the
`priority-flow-control` + `platform trident mmu queue profile` model
documented for Jericho/Tomahawk-based Arista 7060/7280 lines.)

## 3. Validation steps

1. **Classification.** From a host, send RoCE traffic (`ib_write_bw`)
   and simultaneously send bulk TCP (`iperf3`). On the first-hop
   switch, `show interfaces counters queue` must show RoCE on queue 3
   and TCP on queue 0.
2. **PFC on the right priority only.**
   - On the switch: `show priority-flow-control counters interface
     <swp>` should show PFC frames only on priority 3 under load.
   - On the host: `ethtool -S <netdev> | grep -i 'pause\|prio3'` should
     show RX/TX PFC counters incrementing only for priority 3 when
     driven into congestion.
3. **ECN before PFC.** Deliberately create a 3:1 incast (3 senders, 1
   receiver). Watch:
   - Switch WRED/ECN counters on queue 3: they must start incrementing
     *before* PFC TX counters.
   - NIC `rx_vport_cnp_pkts` on the sender should rise.
   - If PFC TX rises before ECN marking, the WRED thresholds are too
     high — lower them.
4. **No PFC on BE traffic.** Saturate queue 0 with TCP; `PFC TX` on
   priority 0 must stay at zero.
5. **PFC watchdog.** Simulate deadlock by forcing a stuck PFC asserter
   (vendor-specific; some NOSes have a `pfc-pause inject` test). The
   watchdog counter must fire within the detect timer and the recovery
   action must clear the queue.
6. **DCQCN reaction.** With the incast still running, confirm RoCE
   throughput stabilises below link rate (fair share) and that no
   RNIC reports `tx_pkt_drops` or `out_of_sequence` errors.

## 4. Rubric / review checklist

- [ ] DSCP 26 (or whatever the student picked) is consistently mapped
      to TC 3 on hosts, access ports, and uplinks.
- [ ] PFC is enabled on **exactly one** priority; not on priority 0 and
      not on all priorities.
- [ ] ECN is enabled on the same priority and WRED thresholds are set
      **below** PFC XOFF (ECN marks first, PFC pauses second).
- [ ] Ingress-pool headroom accounts for the MTU × link-RTT absorption
      requirement, not just a round number.
- [ ] PFC watchdog is configured with a detect/restore pair and a
      defined action (drop or error-disable).
- [ ] Trust is DSCP, not PCP, on routed/untagged server ports.
- [ ] Buffer and WRED values are justified with a sentence of reasoning
      (link speed, RTT, incast degree), not pasted from a vendor
      example verbatim.
- [ ] Host RoCE mode is explicitly set to RoCEv2 (`cma_roce_mode = 2`)
      and the ToS field uses `DSCP << 2`.
- [ ] A validation plan (section 3) is included.
- [ ] No best-effort traffic shares the lossless priority.

## 5. Common mistakes

- **Enabling PFC on priority 0.** Priority 0 is best-effort; pausing
  it is a one-way ticket to host-level back-pressure on TCP and often
  a full fabric-wide stall.
- **Enabling PFC on every priority.** Now the whole switch is at risk
  of a PFC storm from any class.
- **WRED thresholds above PFC thresholds.** PFC will fire first; the
  closed-loop CC never gets a chance to react; the network oscillates.
- **Trusting PCP on routed ports.** PCP lives in the 802.1Q tag; it is
  stripped on untagged routed frames. Use DSCP.
- **Setting ToS = DSCP instead of DSCP << 2.** The ToS byte is
  `DSCP:DSCP:DSCP:DSCP:DSCP:DSCP:ECN:ECN`.
- **Forgetting the PFC watchdog.** A single stuck NIC can freeze a
  priority class across the fabric. The watchdog is mandatory in
  production, not optional.
- **Ignoring MTU mismatch.** If RoCE runs at MTU 9000 on hosts but
  switches run 1500 inside the overlay, every large WRITE drops and
  RoCE collapses silently.

## 6. References

- IEEE 802.1Qbb-2011, *Priority-based Flow Control*:
  https://standards.ieee.org/standard/802_1Qbb-2011.html
- IEEE 802.1Qaz-2011, *Enhanced Transmission Selection*:
  https://standards.ieee.org/standard/802_1Qaz-2011.html
- RFC 3168, *The Addition of Explicit Congestion Notification (ECN) to
  IP*: https://www.rfc-editor.org/rfc/rfc3168
- Zhu, Y. et al., *Congestion Control for Large-Scale RDMA
  Deployments* (DCQCN), SIGCOMM 2015.
- NVIDIA MLNX_OFED, *RoCE Congestion Control* and *Lossless
  Configuration*: https://docs.nvidia.com/networking/
- SONiC, *QoS and Buffer Configuration* design docs:
  https://github.com/sonic-net/SONiC/wiki
- NVIDIA Cumulus Linux, *RDMA over Converged Ethernet — RoCE*:
  https://docs.nvidia.com/networking-ethernet-software/cumulus-linux/
- Arista EOS, *Data Center Bridging and Priority Flow Control*
  configuration guides: https://www.arista.com/en/support/product-documentation
